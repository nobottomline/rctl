package deb

import (
	"archive/tar"
	"bytes"
	"compress/flate"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"strings"
	"sync"

	"github.com/ulikunitz/xz"
	"github.com/ulikunitz/xz/lzma"
)

var (
	gzipHeader10 = [10]byte{0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff}
	xzMagic6     = [6]byte{0xfd, '7', 'z', 'X', 'Z', 0x00}

	flateWriterPool = sync.Pool{
		New: func() any {
			w, err := flate.NewWriter(io.Discard, flate.DefaultCompression)
			if err != nil {
				panic(err)
			}
			return w
		},
	}

	tarCopyBufPool = sync.Pool{
		New: func() any {
			b := make([]byte, 32<<10)
			return &b
		},
	}
)

type xzBlockRecord struct {
	unpadded     uint64
	uncompressed uint64
}

// Prepared holds a validated public rctl .deb with its static AR envelope and
// data archive prefix pre-compressed so repeated Personalize calls only encode
// the ~1 KiB relay plist entry instead of decompressing and recompressing the
// entire package payload. Safe for concurrent Personalize calls.
type Prepared struct {
	info        Info
	arPrefix    []byte   // !<arch>\n + members before data.tar.*
	arSuffix    []byte   // members after data.tar.* (normally empty)
	dataHeader  [60]byte // AR header template for data.tar.*
	dataName    string
	format      string // ".tar", ".tar.gz", ".tar.xz", ".tar.lzma"
	rawPrefix   []byte // uncompressed tar prefix (for .tar and .tar.lzma only)
	gzipPrefix  []byte // RFC 1951 sync-flushed deflate prefix (for .tar.gz)
	gzipCRC     uint32
	gzipSize    uint64
	xzPrefix    []byte          // StreamHeader(12B) + Blocks (for .tar.xz)
	xzFlags     [2]byte         // StreamFlags from prefix header
	xzRecords   []xzBlockRecord // Block records for unified XZ Index
	sourceLen   int
	sourceSum32 uint32
}

// Info returns the validated Debian metadata of the prepared base package.
func (p *Prepared) Info() Info { return p.info }

// MatchesBase reports whether p was prepared from bytes with the same length
// and checksum as base. Used by the relay handler to detect test mutations.
func (p *Prepared) MatchesBase(base []byte) bool {
	return p != nil && len(base) == p.sourceLen && crc32.ChecksumIEEE(base) == p.sourceSum32
}

// Prepare validates a public rctl .deb once and builds a reusable personalization
// template. For .tar, .tar.gz, and .tar.xz packages the output of Personalize is
// a standard single-stream archive accepted by dpkg-deb, gzip, xz, and Go decoders.
func Prepare(publicPackage []byte) (*Prepared, error) {
	if len(publicPackage) == 0 || len(publicPackage) > MaxPackageBytes {
		return nil, fmt.Errorf("package size must be between 1 and %d bytes", MaxPackageBytes)
	}
	members, err := parseAR(publicPackage)
	if err != nil {
		return nil, err
	}
	info, dataIndex, err := inspectEnvelopeAndControl(members)
	if err != nil {
		return nil, err
	}
	tarPrefix, err := extractValidatedTarPrefix(members[dataIndex].name, members[dataIndex].data, info.Architecture, relayConfigPath)
	if err != nil {
		return nil, fmt.Errorf("inspect data archive: %w", err)
	}

	// Pre-encode static AR members before and after data.tar.*, preserving
	// exact member order.
	var arPrefix bytes.Buffer
	arPrefix.Write(arMagic)
	for i := 0; i < dataIndex; i++ {
		if err := writeARMember(&arPrefix, members[i]); err != nil {
			return nil, err
		}
	}
	var arSuffix bytes.Buffer
	for i := dataIndex + 1; i < len(members); i++ {
		if err := writeARMember(&arSuffix, members[i]); err != nil {
			return nil, err
		}
	}

	p := &Prepared{
		info:        info,
		arPrefix:    arPrefix.Bytes(),
		arSuffix:    arSuffix.Bytes(),
		dataHeader:  members[dataIndex].header,
		dataName:    members[dataIndex].name,
		sourceLen:   len(publicPackage),
		sourceSum32: crc32.ChecksumIEEE(publicPackage),
	}

	switch {
	case strings.HasSuffix(p.dataName, ".tar"):
		p.format = ".tar"
		p.rawPrefix = tarPrefix
	case strings.HasSuffix(p.dataName, ".tar.gz"):
		p.format = ".tar.gz"
		var deflateBuf bytes.Buffer
		deflateBuf.Grow(len(members[dataIndex].data))
		fw, err := flate.NewWriter(&deflateBuf, flate.DefaultCompression)
		if err != nil {
			return nil, err
		}
		if _, err := fw.Write(tarPrefix); err != nil {
			return nil, err
		}
		// Flush emits a non-final empty stored sync block leaving the bitstream
		// byte-aligned without closing the DEFLATE stream.
		if err := fw.Flush(); err != nil {
			return nil, err
		}
		p.gzipPrefix = deflateBuf.Bytes()
		p.gzipCRC = crc32.ChecksumIEEE(tarPrefix)
		p.gzipSize = uint64(len(tarPrefix))
	case strings.HasSuffix(p.dataName, ".tar.xz"):
		p.format = ".tar.xz"
		var xzBuf bytes.Buffer
		xzBuf.Grow(len(members[dataIndex].data))
		xw, err := xz.NewWriter(&xzBuf)
		if err != nil {
			return nil, err
		}
		if _, err := xw.Write(tarPrefix); err != nil {
			return nil, err
		}
		if err := xw.Close(); err != nil {
			return nil, err
		}
		prefix, flags, records, err := splitXZStream(xzBuf.Bytes())
		if err != nil {
			return nil, fmt.Errorf("prepare xz prefix: %w", err)
		}
		p.xzPrefix = prefix
		p.xzFlags = flags
		p.xzRecords = records
	case strings.HasSuffix(p.dataName, ".tar.lzma"):
		p.format = ".tar.lzma"
		p.rawPrefix = tarPrefix
	default:
		return nil, fmt.Errorf("unsupported archive compression %q", p.dataName)
	}
	return p, nil
}

// Personalize produces a personalized .deb from the prepared base package.
func (p *Prepared) Personalize(values Personalization) ([]byte, Info, error) {
	if p == nil {
		return nil, Info{}, errors.New("prepared package is nil")
	}
	if err := values.Validate(); err != nil {
		return nil, Info{}, err
	}
	plist, err := renderRelayPlist(values)
	if err != nil {
		return nil, Info{}, err
	}
	tail, err := buildTarEntryWithEOF(relayConfigPath, plist)
	if err != nil {
		return nil, Info{}, err
	}

	// Single output buffer: arPrefix + 60B dataHeader placeholder + dataBytes + pad + arSuffix.
	estData := len(p.rawPrefix) + len(p.gzipPrefix) + len(p.xzPrefix) + len(tail) + 128
	var out bytes.Buffer
	out.Grow(len(p.arPrefix) + 60 + estData + 1 + len(p.arSuffix))
	out.Write(p.arPrefix)
	headerPos := out.Len()
	out.Write(p.dataHeader[:])
	dataStart := out.Len()

	switch p.format {
	case ".tar":
		out.Write(p.rawPrefix)
		out.Write(tail)
	case ".tar.gz":
		if err := p.writeGzip(&out, tail); err != nil {
			return nil, Info{}, err
		}
	case ".tar.xz":
		if err := p.writeXZ(&out, tail); err != nil {
			return nil, Info{}, err
		}
	case ".tar.lzma":
		lw, err := lzma.NewWriter(&out)
		if err != nil {
			return nil, Info{}, err
		}
		if _, err := lw.Write(p.rawPrefix); err != nil {
			return nil, Info{}, err
		}
		if _, err := lw.Write(tail); err != nil {
			return nil, Info{}, err
		}
		if err := lw.Close(); err != nil {
			return nil, Info{}, err
		}
	default:
		return nil, Info{}, fmt.Errorf("unsupported prepared format %q", p.format)
	}

	dataLen := out.Len() - dataStart
	if dataLen > MaxPackageBytes {
		return nil, Info{}, errors.New("ar member exceeds size limit")
	}
	if dataLen%2 != 0 {
		out.WriteByte('\n')
	}
	if len(p.arSuffix) > 0 {
		out.Write(p.arSuffix)
	}
	if out.Len() > MaxPackageBytes {
		return nil, Info{}, errors.New("personalized package exceeds the package size limit")
	}
	result := out.Bytes()
	if !encodeARSize(result[headerPos+48:headerPos+58], dataLen) {
		return nil, Info{}, errors.New("ar member size cannot be encoded")
	}
	return result, p.info, nil
}

func (p *Prepared) writeGzip(out *bytes.Buffer, tail []byte) error {
	// Single-member RFC 1952 GZIP: 10B header + sync-flushed deflate prefix +
	// final deflate block for tail + 8B CRC32/ISIZE trailer.
	out.Write(gzipHeader10[:])
	out.Write(p.gzipPrefix)

	fw := flateWriterPool.Get().(*flate.Writer)
	fw.Reset(out)
	_, writeErr := fw.Write(tail)
	closeErr := fw.Close()
	fw.Reset(io.Discard)
	flateWriterPool.Put(fw)
	if writeErr != nil {
		return writeErr
	}
	if closeErr != nil {
		return closeErr
	}

	crc := crc32.Update(p.gzipCRC, crc32.IEEETable, tail)
	isize := uint32(p.gzipSize + uint64(len(tail)))
	var trailer [8]byte
	binary.LittleEndian.PutUint32(trailer[0:4], crc)
	binary.LittleEndian.PutUint32(trailer[4:8], isize)
	out.Write(trailer[:])
	return nil
}

func (p *Prepared) writeXZ(out *bytes.Buffer, tail []byte) error {
	// Compress only the ~1.5 KiB tail into an independent XZ block using a small
	// 8 KiB dictionary, then splice it into a single standard XZ v1.0.4 stream
	// after the pre-compressed prefix blocks with a unified Index & Footer.
	var tailStream bytes.Buffer
	tailStream.Grow(len(tail) + 128)
	cfg := xz.WriterConfig{DictCap: 8 << 10}
	xw, err := cfg.NewWriter(&tailStream)
	if err != nil {
		return err
	}
	if _, err := xw.Write(tail); err != nil {
		return err
	}
	if err := xw.Close(); err != nil {
		return err
	}
	tailHeadAndBlocks, tailFlags, tailRecords, err := splitXZStream(tailStream.Bytes())
	if err != nil {
		return fmt.Errorf("encode xz tail block: %w", err)
	}
	if tailFlags != p.xzFlags {
		return errors.New("xz stream flags mismatch")
	}
	tailBlocks := tailHeadAndBlocks[12:] // strip 12B StreamHeader

	out.Write(p.xzPrefix)
	out.Write(tailBlocks)

	// Build unified XZ Index.
	var idx bytes.Buffer
	idx.Grow(32 + (len(p.xzRecords)+len(tailRecords))*10)
	idx.WriteByte(0x00) // Index Indicator
	var varbuf [binary.MaxVarintLen64]byte
	n := binary.PutUvarint(varbuf[:], uint64(len(p.xzRecords)+len(tailRecords)))
	idx.Write(varbuf[:n])
	for _, rec := range p.xzRecords {
		n = binary.PutUvarint(varbuf[:], rec.unpadded)
		idx.Write(varbuf[:n])
		n = binary.PutUvarint(varbuf[:], rec.uncompressed)
		idx.Write(varbuf[:n])
	}
	for _, rec := range tailRecords {
		n = binary.PutUvarint(varbuf[:], rec.unpadded)
		idx.Write(varbuf[:n])
		n = binary.PutUvarint(varbuf[:], rec.uncompressed)
		idx.Write(varbuf[:n])
	}
	for idx.Len()%4 != 0 {
		idx.WriteByte(0)
	}
	idxCRC := crc32.ChecksumIEEE(idx.Bytes())
	var crcBuf [4]byte
	binary.LittleEndian.PutUint32(crcBuf[:], idxCRC)
	idx.Write(crcBuf[:])

	out.Write(idx.Bytes())

	// Build 12-byte XZ Stream Footer.
	backwardSize := uint32(idx.Len()/4 - 1)
	var footer [12]byte
	binary.LittleEndian.PutUint32(footer[4:8], backwardSize)
	footer[8] = p.xzFlags[0]
	footer[9] = p.xzFlags[1]
	footer[10] = 'Y'
	footer[11] = 'Z'
	binary.LittleEndian.PutUint32(footer[0:4], crc32.ChecksumIEEE(footer[4:10]))
	out.Write(footer[:])
	return nil
}

// splitXZStream validates a single-stream XZ buffer and splits off its trailing
// Index and 12-byte Stream Footer, returning [StreamHeader+Blocks], StreamFlags,
// and parsed Index Block records.
func splitXZStream(stream []byte) ([]byte, [2]byte, []xzBlockRecord, error) {
	var zeroFlags [2]byte
	if len(stream) < 32 {
		return nil, zeroFlags, nil, errors.New("xz stream too short")
	}
	if !bytes.Equal(stream[0:6], xzMagic6[:]) {
		return nil, zeroFlags, nil, errors.New("invalid xz stream header magic")
	}
	var flags [2]byte
	flags[0], flags[1] = stream[6], stream[7]
	if binary.LittleEndian.Uint32(stream[8:12]) != crc32.ChecksumIEEE(stream[6:8]) {
		return nil, zeroFlags, nil, errors.New("invalid xz stream header crc32")
	}
	footer := stream[len(stream)-12:]
	if footer[10] != 'Y' || footer[11] != 'Z' {
		return nil, zeroFlags, nil, errors.New("invalid xz stream footer magic")
	}
	if binary.LittleEndian.Uint32(footer[0:4]) != crc32.ChecksumIEEE(footer[4:10]) {
		return nil, zeroFlags, nil, errors.New("invalid xz stream footer crc32")
	}
	if footer[8] != flags[0] || footer[9] != flags[1] {
		return nil, zeroFlags, nil, errors.New("xz header/footer flags mismatch")
	}
	backwardSize := binary.LittleEndian.Uint32(footer[4:8])
	indexLen := (uint64(backwardSize) + 1) * 4
	if indexLen < 8 || indexLen > uint64(len(stream)-24) {
		return nil, zeroFlags, nil, errors.New("invalid xz index size")
	}
	indexStart := len(stream) - 12 - int(indexLen)
	indexBytes := stream[indexStart : len(stream)-12]
	if indexBytes[0] != 0x00 {
		return nil, zeroFlags, nil, errors.New("invalid xz index indicator")
	}
	if binary.LittleEndian.Uint32(indexBytes[len(indexBytes)-4:]) != crc32.ChecksumIEEE(indexBytes[:len(indexBytes)-4]) {
		return nil, zeroFlags, nil, errors.New("invalid xz index crc32")
	}
	body := indexBytes[1 : len(indexBytes)-4]
	numRecords, n := binary.Uvarint(body)
	if n <= 0 || numRecords == 0 || numRecords > 1<<20 {
		return nil, zeroFlags, nil, errors.New("invalid xz index record count")
	}
	pos := n
	records := make([]xzBlockRecord, 0, numRecords)
	for i := uint64(0); i < numRecords; i++ {
		unpadded, k := binary.Uvarint(body[pos:])
		if k <= 0 {
			return nil, zeroFlags, nil, errors.New("invalid xz index unpadded size")
		}
		pos += k
		uncompressed, k := binary.Uvarint(body[pos:])
		if k <= 0 {
			return nil, zeroFlags, nil, errors.New("invalid xz index uncompressed size")
		}
		pos += k
		records = append(records, xzBlockRecord{unpadded: unpadded, uncompressed: uncompressed})
	}
	for ; pos < len(body); pos++ {
		if body[pos] != 0 {
			return nil, zeroFlags, nil, errors.New("invalid xz index padding")
		}
	}
	return stream[:indexStart], flags, records, nil
}

// buildTarEntryWithEOF serializes a single mode-0600 regular file tar entry
// followed by the standard 1024-byte tar end-of-archive marker.
func buildTarEntryWithEOF(fileName string, content []byte) ([]byte, error) {
	var buf bytes.Buffer
	buf.Grow(512 + ((len(content) + 511) &^ 511) + 1024)
	tw := tar.NewWriter(&buf)
	if err := tw.WriteHeader(&tar.Header{
		Name:     fileName,
		Typeflag: tar.TypeReg,
		Mode:     0o600,
		Size:     int64(len(content)),
		Uid:      0,
		Gid:      0,
	}); err != nil {
		return nil, err
	}
	if _, err := tw.Write(content); err != nil {
		return nil, err
	}
	if err := tw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// extractValidatedTarPrefix validates every entry in the public data archive
// in a single pass and emits the raw tar bytes (all original entries plus any
// missing parent directories for fileName) WITHOUT the 1024-byte EOF trailer.
func extractValidatedTarPrefix(archiveName string, data []byte, architecture, fileName string) ([]byte, error) {
	reader, closeReader, err := compressedReader(archiveName, data)
	if err != nil {
		return nil, err
	}
	defer closeReader()

	daemon := "usr/local/bin/rctld"
	otherDaemon := "var/jb/" + daemon
	if architecture == "iphoneos-arm64" {
		daemon, otherDaemon = otherDaemon, daemon
	}
	protected := [3]string{relayConfigPath, "var/jb/" + relayConfigPath, daemon}

	var rawTar bytes.Buffer
	tw := tar.NewWriter(&rawTar)
	tr := tar.NewReader(reader)

	seen := make(map[string]struct{}, 64)
	directories := make(map[string]struct{}, 32)
	copyBufPtr := tarCopyBufPool.Get().(*[]byte)
	defer tarCopyBufPool.Put(copyBufPtr)
	copyBuf := *copyBufPtr

	var total int64
	foundDaemon := false
	count := 0
	for ; count < maxArchiveEntries; count++ {
		header, nextErr := tr.Next()
		if errors.Is(nextErr, io.EOF) {
			break
		}
		if nextErr != nil {
			return nil, nextErr
		}
		clean, err := cleanTarName(header.Name)
		if err != nil {
			return nil, err
		}
		if _, dup := seen[clean]; dup {
			return nil, errors.New("duplicate archive path")
		}
		seen[clean] = struct{}{}
		if header.Size < 0 || header.Size > maxArchiveEntryBytes {
			return nil, errors.New("archive entry exceeds size limit")
		}
		total += header.Size
		if total > maxArchiveBytes {
			return nil, errors.New("archive exceeds uncompressed size limit")
		}
		if clean == relayConfigPath || clean == "var/jb/"+relayConfigPath || clean == fileName {
			return nil, errors.New("base package already contains relay configuration")
		}
		for _, target := range protected {
			if len(clean) < len(target) && strings.HasPrefix(target, clean) && target[len(clean)] == '/' && header.Typeflag != tar.TypeDir {
				return nil, errors.New("package contains a non-directory runtime or identity ancestor")
			}
		}
		if clean == otherDaemon {
			return nil, errors.New("package runtime does not match architecture")
		}
		if clean == daemon {
			if !header.FileInfo().Mode().IsRegular() || header.Size == 0 {
				return nil, errors.New("package daemon must be a non-empty regular file")
			}
			foundDaemon = true
		}
		if header.Typeflag == tar.TypeDir {
			directories[strings.TrimSuffix(clean, "/")] = struct{}{}
		}
		cloned := *header
		if err := tw.WriteHeader(&cloned); err != nil {
			return nil, err
		}
		if header.Size > 0 {
			n, err := io.CopyBuffer(tw, io.LimitReader(tr, header.Size), copyBuf)
			if err != nil {
				return nil, err
			}
			if n != header.Size {
				return nil, io.ErrUnexpectedEOF
			}
		}
	}
	if count == maxArchiveEntries {
		return nil, errors.New("archive has too many entries")
	}
	if !foundDaemon {
		return nil, errors.New("package runtime does not match architecture")
	}
	for _, directory := range parentDirectories(fileName) {
		if _, ok := directories[directory]; ok {
			continue
		}
		if err := tw.WriteHeader(&tar.Header{
			Name:     directory + "/",
			Typeflag: tar.TypeDir,
			Mode:     0o755,
			Uid:      0,
			Gid:      0,
		}); err != nil {
			return nil, err
		}
	}
	// Flush pads the last entry to a 512-byte boundary without writing the
	// 1024-byte EOF marker, so appending buildTarEntryWithEOF yields a valid tar.
	if err := tw.Flush(); err != nil {
		return nil, err
	}
	return rawTar.Bytes(), nil
}

func encodeARSize(dst []byte, n int) bool {
	if len(dst) != 10 || n < 0 {
		return false
	}
	// Left-justified ASCII decimal padded with spaces.
	var tmp [20]byte
	i := len(tmp)
	if n == 0 {
		i--
		tmp[i] = '0'
	} else {
		for v := n; v > 0; v /= 10 {
			i--
			tmp[i] = byte('0' + v%10)
		}
	}
	digits := tmp[i:]
	if len(digits) > 10 {
		return false
	}
	copy(dst, digits)
	for j := len(digits); j < 10; j++ {
		dst[j] = ' '
	}
	return true
}

func writeARMember(out *bytes.Buffer, item member) error {
	if len(item.data) > MaxPackageBytes {
		return errors.New("ar member exceeds size limit")
	}
	header := item.header
	if !encodeARSize(header[48:58], len(item.data)) {
		return errors.New("ar member size cannot be encoded")
	}
	out.Write(header[:])
	out.Write(item.data)
	if len(item.data)%2 != 0 {
		out.WriteByte('\n')
	}
	return nil
}
