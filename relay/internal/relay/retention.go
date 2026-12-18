package relay

import (
	"context"
	"time"
)

// historyRetentionEvery is how often the purge runs while the relay is up. The
// first pass runs at start so a long-idle relay catches up immediately.
const historyRetentionEvery = time.Hour

func (s *server) runHistoryRetention(ctx context.Context) {
	if s.cfg.HistoryRetention <= 0 {
		return
	}
	ticker := time.NewTicker(historyRetentionEvery)
	defer ticker.Stop()
	for {
		s.applyHistoryRetention(ctx, time.Now())
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// applyHistoryRetention deletes terminal records older than the retention window:
// revoked controllers (tokens cascade) and enrollment tokens that were revoked,
// used, or expired. Sessions already prune on expiry; audit rows are bounded by
// count, never by this. Returns what was removed so tests and the audit event can
// report it.
func (s *server) applyHistoryRetention(ctx context.Context, now time.Time) (controllers, enrollments int64) {
	if s.cfg.HistoryRetention <= 0 {
		return 0, 0
	}
	cutoff := now.Add(-s.cfg.HistoryRetention).Unix()

	if tx, err := s.db.BeginTx(ctx, nil); err == nil {
		if res, err := tx.ExecContext(ctx, `DELETE FROM controllers WHERE status='revoked' AND revoked_at IS NOT NULL AND revoked_at<?`, cutoff); err == nil {
			controllers, _ = res.RowsAffected()
		} else if s.log != nil {
			s.log.Warn("history retention: controllers", "error", err)
		}
		// Split the three disjoint terminal conditions so SQLite uses the partial
		// indexes instead of a full table scan.
		for _, q := range []string{
			`DELETE FROM enrollments WHERE revoked_at IS NOT NULL AND revoked_at<?`,
			`DELETE FROM enrollments WHERE used_at IS NOT NULL AND used_at<?`,
			`DELETE FROM enrollments WHERE revoked_at IS NULL AND used_at IS NULL AND expires_at<?`,
		} {
			if res, err := tx.ExecContext(ctx, q, cutoff); err == nil {
				n, _ := res.RowsAffected()
				enrollments += n
			} else if s.log != nil {
				s.log.Warn("history retention: enrollments", "error", err)
			}
		}
		if err := tx.Commit(); err != nil {
			_ = tx.Rollback()
			if s.log != nil {
				s.log.Warn("history retention: commit", "error", err)
			}
			controllers, enrollments = 0, 0
		}
	} else if s.log != nil {
		s.log.Warn("history retention: begin", "error", err)
	}

	// Guest grants have an absolute lifetime and single-use invitations. Retain
	// only terminal history; sessions cascade with their owning grant.
	var guestDeleted int64
	var guestErr error
	s.guestGrantsMu.Lock()
	if tx, err := s.db.BeginTx(ctx, nil); err == nil {
		for _, q := range []string{
			`DELETE FROM guest_grants WHERE revoked_at IS NOT NULL AND revoked_at<?`,
			`DELETE FROM guest_grants WHERE expires_at<?`,
			`DELETE FROM guest_grants WHERE claimed_at IS NULL AND claim_deadline<?`,
			`DELETE FROM guest_grants WHERE id IN (SELECT grant_id FROM guest_sessions WHERE ended_at IS NOT NULL AND ended_at<?)`,
		} {
			res, err := tx.ExecContext(ctx, q, cutoff)
			if err != nil {
				guestErr = err
				break
			}
			n, _ := res.RowsAffected()
			guestDeleted += n
		}
		if guestErr == nil {
			guestErr = tx.Commit()
		}
		if guestErr != nil {
			_ = tx.Rollback()
			guestDeleted = 0
		}
	} else {
		guestErr = err
	}
	s.guestGrantsMu.Unlock()
	if guestErr != nil && s.log != nil {
		s.log.Warn("history retention: guest grants", "error", guestErr)
	}
	if guestErr == nil && guestDeleted > 0 {
		s.auditSystem("guest_history_retention_applied", "grants", guestDeleted)
	}
	if controllers > 0 || enrollments > 0 {
		s.auditSystem("history_retention_applied", "controllers", controllers, "enrollments", enrollments,
			"retention_seconds", int64(s.cfg.HistoryRetention.Seconds()))
	}
	return controllers, enrollments
}
