# Controller Transfer DataChannel v2

Label: `controller-transfer`. Device feature: `controller.transfer_v2`.
Transport: reliable, ordered, binary SCTP DataChannel on the screen
PeerConnection of a scoped native controller session (see
[controller operations v1](../controller-operations-v1.md)). It carries bulk
bytes only; every transfer is opened, finished and cancelled by an operation.
Golden frames are in
[`fixtures/controller-transfer-v2.json`](../fixtures/controller-transfer-v2.json).

This is the session-owned successor of [files v1](files-v1.md). It does not use
the legacy process-global upload slot; v1 stays unchanged for browser sessions.

## Frame

Every message is one frame: a 16-byte big-endian header followed by at most
`file_chunk_bytes` (65,536) payload bytes.

```text
offset size field
0      1    version      2
1      1    flags        bit 0 eof, bit 1 error, bit 2 ack; other bits zero
2      4    transfer_num assigned by the device, never 0
6      8    offset       byte offset of the payload in the object
14     2    reserved     zero
16     n    payload
```

A frame with another version, a reserved flag or reserved byte set, a header
shorter than 16 bytes or a payload above the limit is `invalid_frame`. `error`
cannot be combined with `eof` or `ack`; `ack` cannot be combined with `eof`.

- **Data**: no `error`/`ack`. `offset` equals the transfer's next expected
  offset; the payload advances it. `eof` marks the last frame, whose end must
  equal the declared size; a zero-length `eof` frame is valid. Nothing follows
  an upload's `eof` frame: a later data frame, even an empty one, is
  `size_mismatch`.
- **Ack** (device to controller, uploads only): no payload; `offset` is the
  number of bytes written to the temporary file (they become durable at
  commit, which syncs the file before linking it). Sent at least every
  `controller_transfer_ack_bytes` (1 MiB) and after the `eof` frame.
- **Error**: payload is a UTF-8 code from `controller-operations.json`, at most
  64 bytes. It ends the transfer. The device sends one for a read failure or a
  frame it rejects; a controller may send one to abort an upload.

A frame for transfer number 0, an unknown number, another session's number or a
transfer that already ended is `unknown_transfer`. An out-of-order offset is
`offset_mismatch`. Bytes beyond the declared size, or an `eof` before it, are
`size_mismatch`. The device answers each rejected frame with an error frame for
that number (when non-zero) and ends that transfer; other transfers continue.
A transfer that ends this way frees its descriptor, temporary file and slot at
once; `transfer.status` reports it as `failed` with the code until the session
cancels it. A frame naming a transfer that already ended normally (a download
after its `eof`) is answered but does not change it.

Acks and error frames answer the controller's own frames, so a controller that
keeps sending while it stops reading must not grow the device's queue: the
device drops them while more than 64 KiB is queued on the channel above the
transport's own buffer, and drops any message on `controller-transfer` or
`controller-terminal` above 1 MiB. Data frames are sent only while nothing is
queued and never reach either bound.

## Downloads

1. An operation (`files.open`, `media.original`, `media.preview`,
   `screen.snapshot`, `camera.snapshot`, `capture.download`) returns
   `{transfer, transfer_num, size, name, etag}`.
2. The device streams data frames from `offset` (0 unless the operation was
   given one) to `size`, reading with `pread` only while nothing is queued in
   the channel above the transport's own SCTP send buffer. That buffer is the
   in-flight window; the device never assembles a file in memory, and a
   message on another channel of the PeerConnection never waits behind a
   transfer backlog. It sends 16 KiB payloads so a chunk does not hold back
   the realtime channels sharing the association; receivers accept up to
   64 KiB.
3. After the `eof` frame the controller calls `transfer.finish {transfer}` and
   receives `{size, sha256}`. `sha256` is lowercase hex over the whole object,
   bytes 0 to `size`, also when this transfer started at a later offset. The
   controller verifies it against what it stored before exposing the file.
   `finish` releases the transfer. Before the device has sent `eof` it answers
   `size_mismatch` and the transfer continues; a transfer that failed answers
   its failure code; an object that changed while it was read answers
   `etag_mismatch`. Uploads end with `files.upload.commit`, so `finish` on an
   upload handle is `invalid_argument`.
4. `transfer.cancel {transfer}` stops and releases a transfer at any time.

`etag` identifies the object version (device, inode, size and modification
time). To resume after a lost session, open the same object again with
`offset` and the previous `etag`; a changed object is `etag_mismatch`. A session
holds at most `controller_transfer_reads` (4) open read transfers;
`transfer_limit` refuses a fifth. Snapshot and recording exports are private
descriptors, never shared temporary paths.

## Uploads

1. `files.upload.begin {path, size, overwrite}` returns
   `{transfer, transfer_num, offset: 0, size, name}`. Overwrite, and a target
   outside the user area (`/var/mobile`), require a confirmation token; without
   overwrite the commit is atomic no-replace and an existing target is
   `target_exists`. At most `controller_transfer_uploads` (1) upload per
   session; `upload_in_progress` refuses another. Space below the declared size
   plus a safety margin is `insufficient_space`.
2. The controller sends data frames in order, the last with `eof`. The device
   writes to a private temporary file next to the target.
3. `files.upload.commit {transfer, sha256}` checks the exact declared size
   (`size_mismatch`) and the digest (`integrity_mismatch`), fsyncs, and links
   the file into place without replacing (or renames over the target with a
   confirmed overwrite). `size_mismatch` leaves the upload open so the
   controller can send the rest; a digest mismatch, an existing target
   (`target_exists`) or a failed link ends it and deletes the temporary file.
4. `files.upload.cancel {transfer}`, an error frame, session end or revocation
   delete the temporary file.

`transfer.status {transfer}` reports `{offset, size, state}` so a controller can
recover the acknowledged offset while the channel is still open. `state`
is `active`, `complete` (every byte sent or received) or `failed` (with
`error`, the code that ended it).

## Lifecycle

Handles belong to the session that opened them and carry the opening
operation's scope. Session end, lease expiry, revocation or a terminal
PeerConnection state close every descriptor and delete every temporary upload
before the device confirms retirement. A temporary upload interrupted by a
device restart is deleted when the device starts again.

When the controller closes this channel, the device releases what it carried
at once instead of when the PeerConnection ends: it cancels every read and
upload of the session as `transfer.cancel` would, closing their descriptors,
freeing their slots and deleting partial uploads. The channel is not reopened
within the session: the device creates it as the offerer and never
renegotiates. All operations that require `controller.transfer_v2` then
return `operation_unavailable`, including file and media listings, destructive
actions and their confirmations. Recording operations also require this
channel when the controller has no shared identity. See the
[operation contract](../controller-operations-v1.md). A new session has its
own channel and slots.
