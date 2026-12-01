package main

import (
	"crypto/ecdh"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"time"
)

// ---- hand built ClientHello ----

type chOpts struct {
	names     []string // host_name entries in the server_name extension; nil omits the extension
	dupSNI    bool     // send the server_name extension twice
	noSNIExt  bool
	padLen    int  // adds a padding extension of this many bytes
	overflow  bool // extension block length claims more bytes than are present
	trailing  int  // bytes after the ClientHello inside the same record
	hsLenFake int  // if > 0, the handshake header claims this length
}

func u16(n int) []byte { return []byte{byte(n >> 8), byte(n)} }

func ext(t int, data []byte) []byte { return append(append(u16(t), u16(len(data))...), data...) }

func buildHello(o chOpts) []byte {
	var exts []byte
	sniExt := func() []byte {
		var list []byte
		for _, n := range o.names {
			list = append(list, 0)
			list = append(list, u16(len(n))...)
			list = append(list, n...)
		}
		return ext(0, append(u16(len(list)), list...))
	}
	if !o.noSNIExt && o.names != nil {
		exts = append(exts, sniExt()...)
		if o.dupSNI {
			exts = append(exts, sniExt()...)
		}
	}
	exts = append(exts, ext(43, []byte{2, 3, 4})...)
	exts = append(exts, ext(10, []byte{0, 2, 0, 0x1d})...)
	exts = append(exts, ext(13, []byte{0, 4, 4, 3, 8, 4})...)
	ks := make([]byte, 32)
	k, _ := ecdh.X25519().GenerateKey(rand.Reader)
	copy(ks, k.PublicKey().Bytes())
	exts = append(exts, ext(51, append([]byte{0, 36, 0, 0x1d, 0, 32}, ks...))...)
	if o.padLen > 0 {
		exts = append(exts, ext(21, make([]byte, o.padLen))...)
	}
	body := []byte{3, 3}
	r := make([]byte, 32)
	rand.Read(r)
	body = append(body, r...)
	body = append(body, 0)                // session id
	body = append(body, 0, 2, 0x13, 0x01) // TLS_AES_128_GCM_SHA256
	body = append(body, 1, 0)             // compression
	extLen := len(exts)
	if o.overflow {
		extLen += 20
	}
	body = append(body, u16(extLen)...)
	body = append(body, exts...)
	hl := len(body)
	if o.hsLenFake > 0 {
		hl = o.hsLenFake
	}
	hs := append([]byte{1, byte(hl >> 16), byte(hl >> 8), byte(hl)}, body...)
	return append(hs, make([]byte, o.trailing)...)
}

// records splits a handshake message into TLS records of the given payload sizes (the rest goes in the last).
func records(hs []byte, sizes ...int) []byte {
	var out []byte
	for i := 0; len(hs) > 0; i++ {
		n := len(hs)
		if i < len(sizes) && sizes[i] < n {
			n = sizes[i]
		}
		out = append(out, 0x16, 3, 1)
		out = append(out, u16(n)...)
		out = append(out, hs[:n]...)
		hs = hs[n:]
	}
	return out
}

// ---- Go client with a rewriting first write ----

type fragConn struct {
	net.Conn
	mode  string
	wrote bool
}

func (f *fragConn) Write(p []byte) (int, error) {
	if f.wrote || len(p) < 5 || p[0] != 0x16 {
		return f.Conn.Write(p)
	}
	f.wrote = true
	payload := p[5:]
	switch f.mode {
	case "frag2", "frag4", "frag5", "frag1":
		parts := map[string]int{"frag2": 2, "frag4": 4, "frag5": 5}[f.mode]
		var sizes []int
		if f.mode == "frag1" {
			for range payload {
				sizes = append(sizes, 1)
			}
		} else {
			for i := 0; i < parts-1; i++ {
				sizes = append(sizes, 40+i*7)
			}
		}
		var off int
		for i := 0; off < len(payload); i++ {
			n := len(payload) - off
			if i < len(sizes) && sizes[i] < n {
				n = sizes[i]
			}
			rec := append([]byte{0x16, p[1], p[2]}, u16(n)...)
			rec = append(rec, payload[off:off+n]...)
			if _, err := f.Conn.Write(rec); err != nil {
				return 0, err
			}
			off += n
			time.Sleep(3 * time.Millisecond) // force separate TCP segments
		}
	case "tcpbyte": // one valid record, delivered one byte per segment for the first 60 bytes
		for i := 0; i < 60 && i < len(p); i++ {
			if _, err := f.Conn.Write(p[i : i+1]); err != nil {
				return 0, err
			}
			time.Sleep(2 * time.Millisecond)
		}
		if len(p) > 60 {
			if _, err := f.Conn.Write(p[60:]); err != nil {
				return 0, err
			}
		}
	default:
		return f.Conn.Write(p)
	}
	return len(p), nil
}

func echConfigList(publicName string) []byte {
	k, _ := ecdh.X25519().GenerateKey(rand.Reader)
	pub := k.PublicKey().Bytes()
	var c []byte
	c = append(c, 7)       // config_id
	c = append(c, 0, 0x20) // KEM DHKEM(X25519, HKDF-SHA256)
	c = append(c, u16(len(pub))...)
	c = append(c, pub...)
	c = append(c, 0, 4, 0, 1, 0, 1) // one suite: HKDF-SHA256, AES-128-GCM
	c = append(c, 64)               // maximum_name_length
	c = append(c, byte(len(publicName)))
	c = append(c, publicName...)
	c = append(c, 0, 0) // no extensions
	cfg := append([]byte{0xfe, 0x0d}, u16(len(c))...)
	cfg = append(cfg, c...)
	return append(u16(len(cfg)), cfg...)
}

// ---- cases ----

func describe(b []byte, err error, el time.Duration) string {
	if len(b) == 0 {
		switch {
		case err == nil, err == io.EOF:
			return fmt.Sprintf("closed, no bytes (%d ms)", el.Milliseconds())
		default:
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				return fmt.Sprintf("no reply within wait, still open (%d ms)", el.Milliseconds())
			}
			return fmt.Sprintf("%v (%d ms)", simplify(err), el.Milliseconds())
		}
	}
	switch {
	case len(b) >= 7 && b[0] == 0x15:
		return fmt.Sprintf("TLS alert level=%d desc=%d (%d ms)", b[5], b[6], el.Milliseconds())
	case b[0] == 0x16:
		return fmt.Sprintf("TLS handshake record from the gateway (ServerHello), forwarded (%d ms)", el.Milliseconds())
	}
	return fmt.Sprintf("%d bytes starting %x (%d ms)", len(b), b[:min(8, len(b))], el.Milliseconds())
}

func simplify(err error) string {
	s := err.Error()
	if i := strings.LastIndex(s, ": "); i >= 0 && strings.Contains(s, "read tcp") {
		return s[i+2:]
	}
	return s
}

func rawSend(addr string, data []byte, wait time.Duration, drip time.Duration) string {
	c, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return err.Error()
	}
	defer c.Close()
	t0 := time.Now()
	if drip > 0 {
		go func() {
			for i := 0; i < len(data); i++ {
				if _, err := c.Write(data[i : i+1]); err != nil {
					return
				}
				time.Sleep(drip)
			}
		}()
	} else if len(data) > 0 {
		if _, err := c.Write(data); err != nil {
			return "write: " + simplify(err)
		}
	}
	_ = c.SetReadDeadline(time.Now().Add(wait))
	buf := make([]byte, 4096)
	n, err := c.Read(buf)
	return describe(buf[:n], err, time.Since(t0))
}

func goClient(c *common, mode string, serverName string, ech string) string {
	t0 := time.Now()
	raw, err := net.DialTimeout("tcp", c.addr, 5*time.Second)
	if err != nil {
		return err.Error()
	}
	defer raw.Close()
	cfg := c.tlsConfig()
	cfg.ServerName = serverName
	if serverName == "" {
		cfg.InsecureSkipVerify = true // Go sends no SNI at all for an empty ServerName
	}
	if ech != "" {
		cfg.EncryptedClientHelloConfigList = echConfigList(ech)
	}
	tc := tls.Client(&fragConn{Conn: raw, mode: mode}, cfg)
	_ = tc.SetDeadline(time.Now().Add(8 * time.Second))
	if err := tc.Handshake(); err != nil {
		return fmt.Sprintf("handshake failed: %v (%d ms)", simplify(err), time.Since(t0).Milliseconds())
	}
	cn := &conn{Conn: tc}
	cn.br = newReader(tc)
	st, _, _, _, err := cn.get(c.sni, "/ping")
	return fmt.Sprintf("handshake ok, GET /ping -> %d err=%v (%d ms)", st, err, time.Since(t0).Milliseconds())
}

func cmdRaw(args []string) {
	var c common
	fs := flag.NewFlagSet("raw", flag.ExitOnError)
	c.flags(fs)
	which := fs.String("case", "all", "case name or all")
	wait := fs.Duration("wait", 3*time.Second, "how long to wait for a reply")
	slow := fs.Bool("slow", false, "include the stall and drip cases (they run until the forwarder's hello timeout)")
	pub := fs.String("public-name", "public.g0.test", "ECH config public_name for the ech-other case")
	fs.Parse(args)
	good := c.sni
	type tc struct {
		name string
		run  func() string
		slow bool
	}
	h := func(o chOpts, sizes ...int) func() string {
		return func() string { return rawSend(c.addr, records(buildHello(o), sizes...), *wait, 0) }
	}
	cases := []tc{
		{"valid-go-client", func() string { return goClient(&c, "", good, "") }, false},
		{"tcp-bytewise-valid", func() string { return goClient(&c, "tcpbyte", good, "") }, false},
		{"fragmented-2-records-valid", func() string { return goClient(&c, "frag2", good, "") }, false},
		{"fragmented-4-records-valid", func() string { return goClient(&c, "frag4", good, "") }, false},
		{"fragmented-5-records", func() string { return goClient(&c, "frag5", good, "") }, false},
		{"fragmented-1-byte-records", func() string { return goClient(&c, "frag1", good, "") }, false},
		{"no-sni (real client hello)", func() string { return goClient(&c, "", "", "") }, false},
		{"unknown-sni", func() string { return goClient(&c, "", "other.g0.test", "") }, false},
		{"ech-outer-other-public-name", func() string { return goClient(&c, "", good, *pub) }, false},
		{"ech-outer-is-gateway-name", func() string { return goClient(&c, "", good, good) }, false},
		{"sni-uppercase", h(chOpts{names: []string{strings.ToUpper(good)}}), false},
		{"sni-trailing-dot", h(chOpts{names: []string{good + "."}}), false},
		{"sni-ip-literal", h(chOpts{names: []string{"192.0.2.1"}}), false},
		{"sni-with-nul", h(chOpts{names: []string{good + "\x00.evil.test"}}), false},
		{"sni-300-bytes", h(chOpts{names: []string{strings.Repeat("a", 63) + "." + strings.Repeat("b", 63) + "." + strings.Repeat("c", 63) + "." + strings.Repeat("d", 63) + "." + good}}), false},
		{"sni-empty-name", h(chOpts{names: []string{""}}), false},
		{"sni-two-host-names", h(chOpts{names: []string{good, "other.g0.test"}}), false},
		{"sni-extension-twice", h(chOpts{names: []string{good}, dupSNI: true}), false},
		{"no-sni-extension", h(chOpts{noSNIExt: true, names: []string{good}}), false},
		{"extensions-length-overflow", h(chOpts{names: []string{good}, overflow: true}), false},
		{"bytes-after-hello-in-record", h(chOpts{names: []string{good}, trailing: 4}), false},
		{"hello-padding-12k-one-record", h(chOpts{names: []string{good}, padLen: 12000}), false},
		{"hello-padding-20k-two-records", h(chOpts{names: []string{good}, padLen: 20000}, 16384), false},
		{"handshake-length-0xffffff", h(chOpts{names: []string{good}, hsLenFake: 0xffffff}), false},
		{"record-length-65535", func() string {
			return rawSend(c.addr, append([]byte{0x16, 3, 1, 0xff, 0xff}, make([]byte, 2000)...), *wait, 0)
		}, false},
		{"plain-http-get", func() string { return rawSend(c.addr, []byte("GET / HTTP/1.1\r\nHost: "+good+"\r\n\r\n"), *wait, 0) }, false},
		{"random-64-bytes", func() string { b := make([]byte, 64); rand.Read(b); return rawSend(c.addr, b, *wait, 0) }, false},
		{"sslv2-hello", func() string { return rawSend(c.addr, []byte{0x80, 0x2e, 1, 3, 1, 0, 0x15, 0, 0, 0, 0x10}, *wait, 0) }, false},
		{"tls-alert-record-first", func() string { return rawSend(c.addr, []byte{0x15, 3, 3, 0, 2, 2, 40}, *wait, 0) }, false},
		{"record-version-0x0200", func() string { return rawSend(c.addr, []byte{0x16, 2, 0, 0, 5, 1, 0, 0, 1, 0}, *wait, 0) }, false},
		{"close-after-3-bytes", func() string {
			cn, err := net.Dial("tcp", c.addr)
			if err != nil {
				return err.Error()
			}
			cn.Write([]byte{0x16, 3, 1})
			cn.Close()
			return "client closed after 3 bytes (see forwarder counter closed_before_hello)"
		}, false},
		{"stall-after-3-bytes", func() string { return rawSend(c.addr, []byte{0x16, 3, 1}, 12*time.Second, 0) }, true},
		{"drip-1-byte-per-second", func() string {
			return rawSend(c.addr, records(buildHello(chOpts{names: []string{good}})), 12*time.Second, time.Second)
		}, true},
	}
	for _, x := range cases {
		if x.slow && !*slow {
			continue
		}
		if *which != "all" && *which != x.name {
			continue
		}
		fmt.Printf("%-34s %s\n", x.name, x.run())
		time.Sleep(60 * time.Millisecond)
	}
	_ = os.Stdout
	_ = binary.BigEndian
}
