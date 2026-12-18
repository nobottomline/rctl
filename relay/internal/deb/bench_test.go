package deb

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"io"
	"strings"
	"testing"

	"github.com/ulikunitz/xz"
)

var benchSinkBytes []byte

// realisticPayload builds deterministic mixed binary/text bytes (~50% compressible)
// resembling an iOS Mach-O daemon + embedded web bundle so compression benchmarks
// reflect real package workloads instead of all-zero buffers.
func realisticPayload(size int) []byte {
	out := make([]byte, size)
	var x uint64 = 0x9e3779b97f4a7c15
	for i := 0; i < size; {
		// Alternate 512B pseudo-random binary blocks and 512B structured ASCII/code blocks.
		end := min(i+512, size)
		for ; i < end; i++ {
			x ^= x << 13
			x ^= x >> 7
			x ^= x << 17
			out[i] = byte(x)
		}
		end = min(i+512, size)
		const snippet = "function renderFrame(ctx,buf,len){if(len<=0)return;ctx.draw(buf,0,len);}/*rctl*/"
		for j := 0; i < end; i, j = i+1, (j+1)%len(snippet) {
			out[i] = snippet[j]
		}
	}
	return out
}

func realisticFixturePackage(b *testing.B, format string, payloadSize int) []byte {
	b.Helper()
	control := fixtureControlBench(b, "Package: com.greatlove.rctl\nVersion: 0.4.4\nArchitecture: iphoneos-arm\n")
	payload := realisticPayload(payloadSize)

	var tarData bytes.Buffer
	tw := tar.NewWriter(&tarData)
	for _, dir := range []string{"usr/", "usr/local/", "usr/local/bin/", "var/", "var/mobile/", "var/mobile/rctl/"} {
		if err := tw.WriteHeader(&tar.Header{Name: dir, Mode: 0o755, Typeflag: tar.TypeDir}); err != nil {
			b.Fatal(err)
		}
	}
	daemonBytes := payload[:payloadSize/2]
	webBytes := payload[payloadSize/2:]
	if err := tw.WriteHeader(&tar.Header{Name: "usr/local/bin/rctld", Mode: 0o755, Typeflag: tar.TypeReg, Size: int64(len(daemonBytes))}); err != nil {
		b.Fatal(err)
	}
	if _, err := tw.Write(daemonBytes); err != nil {
		b.Fatal(err)
	}
	if err := tw.WriteHeader(&tar.Header{Name: "var/mobile/rctl/index.html", Mode: 0o644, Typeflag: tar.TypeReg, Size: int64(len(webBytes))}); err != nil {
		b.Fatal(err)
	}
	if _, err := tw.Write(webBytes); err != nil {
		b.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		b.Fatal(err)
	}

	var data bytes.Buffer
	switch format {
	case "data.tar.gz":
		zw := gzip.NewWriter(&data)
		if _, err := zw.Write(tarData.Bytes()); err != nil {
			b.Fatal(err)
		}
		if err := zw.Close(); err != nil {
			b.Fatal(err)
		}
	case "data.tar.xz":
		xw, err := xz.NewWriter(&data)
		if err != nil {
			b.Fatal(err)
		}
		if _, err := xw.Write(tarData.Bytes()); err != nil {
			b.Fatal(err)
		}
		if err := xw.Close(); err != nil {
			b.Fatal(err)
		}
	default:
		b.Fatalf("unsupported format %s", format)
	}

	result, err := writeAR([]member{
		fixtureMember("debian-binary", []byte("2.0\n")),
		fixtureMember("control.tar.gz", control),
		fixtureMember(format, data.Bytes()),
	})
	if err != nil {
		b.Fatal(err)
	}
	return result
}

func fixtureControlBench(b *testing.B, content string) []byte {
	b.Helper()
	var tarData bytes.Buffer
	tw := tar.NewWriter(&tarData)
	if err := tw.WriteHeader(&tar.Header{Name: "./control", Mode: 0o644, Typeflag: tar.TypeReg, Size: int64(len(content))}); err != nil {
		b.Fatal(err)
	}
	if _, err := io.WriteString(tw, content); err != nil {
		b.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		b.Fatal(err)
	}
	var compressed bytes.Buffer
	zw := gzip.NewWriter(&compressed)
	if _, err := zw.Write(tarData.Bytes()); err != nil {
		b.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		b.Fatal(err)
	}
	return compressed.Bytes()
}

func BenchmarkDebPersonalizeGzip2MB(b *testing.B) {
	base := realisticFixturePackage(b, "data.tar.gz", 2<<20)
	values := Personalization{
		RelayURL:   "wss://relay.example.test/device",
		Token:      "enroll_bench_" + strings.Repeat("a", 40),
		DeviceName: "Bench iPad Pro",
	}
	b.SetBytes(int64(len(base)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, _, err := Personalize(base, values)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkBytes = out
	}
}

func BenchmarkDebPersonalizeXZ2MB(b *testing.B) {
	base := realisticFixturePackage(b, "data.tar.xz", 2<<20)
	values := Personalization{
		RelayURL:   "wss://relay.example.test/device",
		Token:      "enroll_bench_" + strings.Repeat("b", 40),
		DeviceName: "Bench iPad Pro",
	}
	b.SetBytes(int64(len(base)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, _, err := Personalize(base, values)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkBytes = out
	}
}

func BenchmarkDebPreparedPersonalizeGzip2MB(b *testing.B) {
	base := realisticFixturePackage(b, "data.tar.gz", 2<<20)
	prep, err := Prepare(base)
	if err != nil {
		b.Fatal(err)
	}
	values := Personalization{
		RelayURL:   "wss://relay.example.test/device",
		Token:      "enroll_bench_" + strings.Repeat("a", 40),
		DeviceName: "Bench iPad Pro",
	}
	b.SetBytes(int64(len(base)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, _, err := prep.Personalize(values)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkBytes = out
	}
}

func BenchmarkDebPreparedPersonalizeXZ2MB(b *testing.B) {
	base := realisticFixturePackage(b, "data.tar.xz", 2<<20)
	prep, err := Prepare(base)
	if err != nil {
		b.Fatal(err)
	}
	values := Personalization{
		RelayURL:   "wss://relay.example.test/device",
		Token:      "enroll_bench_" + strings.Repeat("b", 40),
		DeviceName: "Bench iPad Pro",
	}
	b.SetBytes(int64(len(base)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, _, err := prep.Personalize(values)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkBytes = out
	}
}
