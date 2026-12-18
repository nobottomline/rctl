package relay

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	_ "modernc.org/sqlite"

	"github.com/nobottomline/rctl/relay/internal/deb"
)

// Version is the build version, overridable via -ldflags "-X ...relay.Version=...".
var Version = "dev"

type cachedPublicOrigin struct {
	raw       string
	canonical string
}

type server struct {
	cfg    config
	db     *sql.DB
	readDB *sql.DB
	log    *slog.Logger

	startedAt time.Time

	mu      sync.RWMutex
	devices map[string]*deviceConn
	limiter *rateLimiter

	publicOrigin   atomic.Pointer[cachedPublicOrigin]
	lastNoncePrune atomic.Int64

	stmtMu sync.Mutex
	stmts  [stmtCount]atomic.Pointer[cachedStmt]

	deviceSecrets  deviceSecretCache
	controllerKeys controllerKeyCache

	hostUpdateMu     sync.Mutex
	hostUpdateSocket string
	hostUpdateClient *http.Client

	controlPageMu    sync.RWMutex
	controlPageCache cachedControlPage

	controllerSignalsMu sync.Mutex
	controllerGrantsMu  sync.Mutex
	controllerSignals   map[string]map[string]context.CancelFunc

	guestGrantsMu      sync.Mutex
	guestConnectionsMu sync.Mutex
	guestConnections   map[string]map[string]*guestConnection

	packageMu           sync.Mutex
	publicPackage       []byte
	publicPackageInfo   deb.Info
	publicPrepared      *deb.Prepared
	rootlessPackage     []byte
	rootlessPackageInfo deb.Info
	rootlessPrepared    *deb.Prepared
}

func (s *server) readerDB() *sql.DB {
	if s.readDB != nil {
		return s.readDB
	}
	return s.db
}

func (s *server) close() {
	s.closePreparedStmts()
	if s.readDB != nil {
		_ = s.readDB.Close()
	}
	if s.db != nil {
		_ = s.db.Close()
	}
}

func Run() {
	cfg, err := loadConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "config error: %v\n", err)
		os.Exit(2)
	}

	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	if err := os.MkdirAll(filepath.Dir(cfg.DatabasePath), 0o700); err != nil {
		logger.Error("create database dir", "error", err)
		os.Exit(1)
	}

	db, readDB, err := openRelayDB(cfg.DatabasePath)
	if err != nil {
		logger.Error("open database", "error", err)
		os.Exit(1)
	}

	s := &server{
		cfg:       cfg,
		db:        db,
		readDB:    readDB,
		log:       logger,
		startedAt: time.Now(),
		devices:   make(map[string]*deviceConn),
		limiter:   newRateLimiter(5 * time.Minute),
	}
	if cfg.PublicPackagePath != "" {
		packageData, packageInfo, prepared, err := loadPublicPackagePrepared(cfg.PublicPackagePath)
		if err != nil || packageInfo.Architecture != "iphoneos-arm" {
			logger.Error("load public device package", "error", err)
			os.Exit(1)
		}
		s.publicPackage = packageData
		s.publicPackageInfo = packageInfo
		s.publicPrepared = prepared
		logger.Info("public device package ready", "version", packageInfo.Version, "format", packageInfo.DataFormat)
	}
	if cfg.RootlessPackagePath != "" {
		packageData, packageInfo, prepared, err := loadPublicPackagePrepared(cfg.RootlessPackagePath)
		if err != nil || packageInfo.Architecture != "iphoneos-arm64" {
			logger.Error("load rootless device package (expected iphoneos-arm64)", "error", err)
			os.Exit(1)
		}
		s.rootlessPackage = packageData
		s.rootlessPackageInfo = packageInfo
		s.rootlessPrepared = prepared
		logger.Info("rootless device package ready", "version", packageInfo.Version)
	}
	if err := s.migrate(context.Background()); err != nil {
		logger.Error("migrate database", "error", err)
		os.Exit(1)
	}

	mux := http.NewServeMux()
	s.routes(mux)

	retentionCtx, stopRetention := context.WithCancel(context.Background())
	defer stopRetention()
	go s.runHistoryRetention(retentionCtx)

	httpServer := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           s.securityHeaders(s.requestLog(mux)),
		ReadHeaderTimeout: 10 * time.Second,
		BaseContext: func(net.Listener) context.Context {
			return context.Background()
		},
	}

	go func() {
		logger.Info("relay listening", "addr", cfg.ListenAddr, "public_url", cfg.PublicURL, "insecure", cfg.AllowInsecure)
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("server failed", "error", err)
			os.Exit(1)
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(ctx)
	s.close()
}

func (s *server) routes(mux *http.ServeMux) {
	s.guestRoutes(mux)
	mux.HandleFunc("GET /", s.handleRoot)
	mux.HandleFunc("GET /admin", s.handleAdminRoot)
	mux.Handle("GET /admin/{path...}", s.handleAdminAssets())
	mux.HandleFunc("GET /healthz", s.handleHealth)
	mux.HandleFunc("GET /v1/capabilities", s.handleCapabilities)
	mux.HandleFunc("POST /api/admin/login", s.withAdminOrigin(s.withRateLimit("login", s.cfg.LoginLimit, s.handleAdminLogin)))
	mux.HandleFunc("POST /api/admin/logout", s.withAdminOrigin(s.withAdmin(s.handleAdminLogout)))
	mux.HandleFunc("POST /api/admin/sessions/revoke-others", s.adminWrite(s.handleRevokeOtherSessions))
	s.registerAdminRoutes(mux)
	mux.HandleFunc("GET /proxy/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelHTTP))
	mux.HandleFunc("POST /proxy/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelHTTP))
	mux.HandleFunc("PUT /proxy/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelHTTP))
	mux.HandleFunc("PATCH /proxy/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelHTTP))
	mux.HandleFunc("DELETE /proxy/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelHTTP))
	mux.HandleFunc("GET /stream/devices/{id}/{path...}", s.adminTunnel(s.handleTunnelStream))
	mux.HandleFunc("GET /term/devices/{id}", s.adminTunnel(s.handleTunnelTermWS))
	mux.HandleFunc("GET /signal/devices/{id}", s.adminTunnel(s.handleSignalWS))
	mux.HandleFunc("GET /device", s.withRateLimit("device", s.cfg.DeviceLimit, s.handleDeviceWS))
	mux.HandleFunc("GET /device-streams/{streamID}", s.withRateLimit("device", s.cfg.DeviceLimit, s.handleDeviceStreamWS))
	mux.HandleFunc("POST /api/controller/pairings/{id}/claim", s.withRateLimit("controller", s.cfg.ControllerLimit, s.handleClaimControllerPairing))
	mux.HandleFunc("POST /api/controller/token/refresh", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("refresh", s.handleRefreshControllerToken)))
	mux.HandleFunc("GET /api/controller/me", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("access", s.handleControllerMe)))
	mux.HandleFunc("POST /api/controller/me/revoke", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("access", s.handleRevokeCurrentController)))
	// Heartbeats have a separate ingress budget so many controllers behind one
	// NAT cannot exhaust pairing/refresh capacity. A per-identity limit follows auth.
	mux.HandleFunc("POST /api/controller/presence", s.withRateLimit("controller-presence", rateLimitConfig{Max: 6000, Window: time.Minute}, s.withControllerToken("access", s.handleControllerPresence)))
	mux.HandleFunc("POST /api/controller/me/client", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("access", s.handleUpdateControllerClient)))
	mux.HandleFunc("GET /api/controller/devices", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("access", s.handleListControllerDevices)))
	mux.HandleFunc("GET /api/controller/devices/{id}/signal", s.withRateLimit("controller", s.cfg.ControllerLimit, s.withControllerToken("access", s.handleSignalWS)))
	mux.HandleFunc("GET /client/devices/{id}", s.withTunnelOrigin(s.withAdmin(s.handleClientWS)))
	mux.HandleFunc("GET /control/devices/{id}", s.withTunnelOrigin(s.withAdmin(s.handleControlPage)))
}
