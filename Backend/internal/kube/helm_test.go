package kube

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"fmt"
	"strings"
	"testing"
)

func buildTestTarGz(t *testing.T, entries []struct {
	name     string
	body     string
	typeflag byte
}) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for _, entry := range entries {
		tf := entry.typeflag
		if tf == 0 {
			tf = tar.TypeReg
		}
		if err := tw.WriteHeader(&tar.Header{
			Name:     entry.name,
			Mode:     0o644,
			Size:     int64(len(entry.body)),
			Typeflag: tf,
		}); err != nil {
			t.Fatalf("write header %q: %v", entry.name, err)
		}
		if tf == tar.TypeReg || tf == tar.TypeRegA {
			if _, err := tw.Write([]byte(entry.body)); err != nil {
				t.Fatalf("write body %q: %v", entry.name, err)
			}
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatalf("close tar: %v", err)
	}
	if err := gz.Close(); err != nil {
		t.Fatalf("close gzip: %v", err)
	}
	return buf.Bytes()
}

func TestLoadBoundedHelmArchiveAcceptsValidChart(t *testing.T) {
	archive := buildTestTarGz(t, []struct {
		name     string
		body     string
		typeflag byte
	}{
		{name: "demo/", typeflag: tar.TypeDir},
		{name: "demo/Chart.yaml", body: "apiVersion: v2\nname: demo\nversion: 1.0.0\n"},
		{name: "demo/templates/cm.yaml", body: "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\n"},
	})
	chart, err := loadBoundedHelmArchive(archive)
	if err != nil {
		t.Fatalf("loadBoundedHelmArchive() error = %v", err)
	}
	if chart.Name() != "demo" || chart.Metadata.Version != "1.0.0" {
		t.Fatalf("unexpected chart metadata: %#v", chart.Metadata)
	}
}

func TestLoadBoundedHelmArchiveRejectsUnsafePathsAndDuplicates(t *testing.T) {
	cases := []struct {
		name    string
		entries []struct {
			name     string
			body     string
			typeflag byte
		}
		wantErr string
	}{
		{
			name: "bare dot-dot",
			entries: []struct {
				name     string
				body     string
				typeflag byte
			}{{name: "..", typeflag: tar.TypeDir}},
			wantErr: "unsafe path",
		},
		{
			name: "parent traversal",
			entries: []struct {
				name     string
				body     string
				typeflag byte
			}{{name: "demo/../../etc/passwd", body: "x"}},
			wantErr: "unsafe path",
		},
		{
			name: "duplicate entry",
			entries: []struct {
				name     string
				body     string
				typeflag byte
			}{
				{name: "demo/Chart.yaml", body: "apiVersion: v2\nname: demo\nversion: 1.0.0\n"},
				{name: "./demo/Chart.yaml", body: "apiVersion: v2\nname: evil\nversion: 9.9.9\n"},
			},
			wantErr: "duplicate entry",
		},
		{
			name: "symlink entry",
			entries: []struct {
				name     string
				body     string
				typeflag byte
			}{{name: "demo/link", typeflag: tar.TypeSymlink}},
			wantErr: "non-regular entry",
		},
		{
			name: "backslash path",
			entries: []struct {
				name     string
				body     string
				typeflag byte
			}{{name: `demo\Chart.yaml`, body: "x"}},
			wantErr: "unsafe path",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			archive := buildTestTarGz(t, tc.entries)
			_, err := loadBoundedHelmArchive(archive)
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("error = %v, want substring %q", err, tc.wantErr)
			}
		})
	}
}

func TestLoadBoundedHelmArchiveRejectsEntryCountBomb(t *testing.T) {
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for i := 0; i <= maxHelmChartEntries; i++ {
		if err := tw.WriteHeader(&tar.Header{
			Name:     "d/",
			Mode:     0o755,
			Typeflag: tar.TypeDir,
		}); err != nil {
			t.Fatalf("write dir header %d: %v", i, err)
		}
	}
	_ = tw.Close()
	_ = gz.Close()

	_, err := loadBoundedHelmArchive(buf.Bytes())
	if err == nil || !strings.Contains(err.Error(), "entry limit") {
		t.Fatalf("error = %v, want entry limit error", err)
	}
}

func makeRawTarHeader(name string, size int64, typeflag byte) [512]byte {
	var hdr [512]byte
	copy(hdr[0:100], name)
	copy(hdr[100:108], "0000644\x00")
	copy(hdr[108:116], "0000000\x00")
	copy(hdr[116:124], "0000000\x00")
	copy(hdr[124:136], fmt.Sprintf("%011o\x00", size))
	copy(hdr[136:148], "00000000000\x00")
	for i := 148; i < 156; i++ {
		hdr[i] = ' '
	}
	hdr[156] = typeflag
	copy(hdr[257:263], "ustar\x00")
	copy(hdr[263:265], "00")
	var sum uint64
	for _, b := range hdr {
		sum += uint64(b)
	}
	copy(hdr[148:156], fmt.Sprintf("%06o\x00 ", sum))
	return hdr
}

func paxRecord(key, value string) []byte {
	body := " " + key + "=" + value + "\n"
	length := len(body) + 1
	for {
		rec := fmt.Sprintf("%d%s", length, body)
		if len(rec) == length {
			return []byte(rec)
		}
		length = len(rec)
	}
}

func TestLoadBoundedHelmArchiveRejectsNULByteInPAXPath(t *testing.T) {
	paxPayload := paxRecord("path", "demo/Chart.yaml\x00.txt")
	var raw bytes.Buffer
	paxHdr := makeRawTarHeader("PaxHeaders.0/chart", int64(len(paxPayload)), tar.TypeXHeader)
	raw.Write(paxHdr[:])
	raw.Write(paxPayload)
	if pad := (512 - (len(paxPayload) % 512)) % 512; pad > 0 {
		raw.Write(make([]byte, pad))
	}
	fileHdr := makeRawTarHeader("demo/Chart.yaml", 0, tar.TypeReg)
	raw.Write(fileHdr[:])
	raw.Write(make([]byte, 1024))

	var compressed bytes.Buffer
	gz := gzip.NewWriter(&compressed)
	if _, err := gz.Write(raw.Bytes()); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}

	_, err := loadBoundedHelmArchive(compressed.Bytes())
	if err == nil || (!strings.Contains(err.Error(), "NUL byte") && !strings.Contains(err.Error(), "invalid tar header")) {
		t.Fatalf("error = %v, want rejection for NUL byte in PAX path", err)
	}
}
