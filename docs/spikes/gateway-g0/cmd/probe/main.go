// probe is the G0 measurement client: handshake and request latency, throughput, idle and active connection
// holders for memory sizing, and the certificate renewal continuity watcher. Malformed input cases are in raw.go.
package main

import (
	"bufio"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type common struct {
	addr, sni, ca, pin string
}

func (c *common) flags(fs *flag.FlagSet) {
	fs.StringVar(&c.addr, "addr", "127.0.0.1:443", "host:port to connect to (the SNI is separate)")
	fs.StringVar(&c.sni, "sni", "gw.g0.test", "SNI and certificate name to verify")
	fs.StringVar(&c.ca, "ca", "", "PEM file with the CA root the certificate must chain to")
	fs.StringVar(&c.pin, "pin", "", "optional: required SHA-256 of the leaf certificate, hex")
}

func (c *common) tlsConfig() *tls.Config {
	cfg := &tls.Config{ServerName: c.sni, MinVersion: tls.VersionTLS13, NextProtos: []string{"http/1.1"}}
	if c.ca != "" {
		b, err := os.ReadFile(c.ca)
		if err != nil {
			fatal(err)
		}
		cfg.RootCAs = x509.NewCertPool()
		cfg.RootCAs.AppendCertsFromPEM(b)
	}
	return cfg
}

func fatal(err error) { fmt.Fprintln(os.Stderr, "probe:", err); os.Exit(1) }

type conn struct {
	*tls.Conn
	br       *bufio.Reader
	tcpDur   time.Duration
	hsDur    time.Duration
	leafHash string
}

func (c *common) dial() (*conn, error) {
	t0 := time.Now()
	raw, err := net.DialTimeout("tcp", c.addr, 10*time.Second)
	if err != nil {
		return nil, err
	}
	t1 := time.Now()
	tc := tls.Client(raw, c.tlsConfig())
	_ = tc.SetDeadline(time.Now().Add(15 * time.Second))
	if err := tc.Handshake(); err != nil {
		raw.Close()
		return nil, err
	}
	_ = tc.SetDeadline(time.Time{})
	st := tc.ConnectionState()
	h := sha256.Sum256(st.PeerCertificates[0].Raw)
	hx := hex.EncodeToString(h[:])
	if c.pin != "" && c.pin != hx {
		raw.Close()
		return nil, fmt.Errorf("leaf pin mismatch: got %s", hx)
	}
	return &conn{Conn: tc, br: bufio.NewReaderSize(tc, 32<<10), tcpDur: t1.Sub(t0), hsDur: time.Since(t1), leafHash: hx}, nil
}

// get issues one HTTP/1.1 GET and drains the body. It returns time to first byte and the body length.
func (c *conn) get(host, path string) (status int, n int64, ttfb time.Duration, body []byte, err error) {
	t0 := time.Now()
	if _, err = fmt.Fprintf(c, "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n", path, host); err != nil {
		return
	}
	if _, err = c.br.Peek(1); err != nil {
		return
	}
	ttfb = time.Since(t0)
	res, err := http.ReadResponse(c.br, nil)
	if err != nil {
		return
	}
	defer res.Body.Close()
	status = res.StatusCode
	if res.ContentLength >= 0 && res.ContentLength < 4096 {
		body, err = io.ReadAll(res.Body)
		n = int64(len(body))
		return
	}
	n, err = io.Copy(io.Discard, res.Body)
	return
}

func pct(d []time.Duration, p float64) time.Duration {
	if len(d) == 0 {
		return 0
	}
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	return d[min(len(d)-1, int(float64(len(d))*p))]
}

func ms(d time.Duration) string { return fmt.Sprintf("%.2f", d.Seconds()*1000) }

func main() {
	if len(os.Args) < 2 {
		fatal(fmt.Errorf("usage: probe hello|bulk|idle|active|watch|raw [flags]"))
	}
	args := os.Args[2:]
	switch os.Args[1] {
	case "hello":
		cmdHello(args)
	case "bulk":
		cmdBulk(args)
	case "idle":
		cmdIdle(args)
	case "active":
		cmdActive(args)
	case "watch":
		cmdWatch(args)
	case "raw":
		cmdRaw(args)
	default:
		fatal(fmt.Errorf("unknown command"))
	}
}

// hello: certificate details plus latency distributions (fresh connection and warm request).
func cmdHello(args []string) {
	var c common
	fs := flag.NewFlagSet("hello", flag.ExitOnError)
	c.flags(fs)
	n := fs.Int("n", 200, "fresh connections")
	req := fs.Int("req", 500, "requests on one warm connection")
	fs.Parse(args)
	var tcpD, hsD, fullD, warm []time.Duration
	for i := 0; i < *n; i++ {
		t0 := time.Now()
		cn, err := c.dial()
		if err != nil {
			fatal(err)
		}
		if i == 0 {
			st := cn.ConnectionState()
			leaf := st.PeerCertificates[0]
			_, _, _, body, _ := cn.get(c.sni, "/")
			fmt.Printf("tls=%s cipher=%s alpn=%q peer-certs=%d\nleaf: subject=%s issuer=%s serial=%x notAfter=%s sha256=%s\nverified against root %q chain len %d\ngateway saw: %s\n",
				tls.VersionName(st.Version), tls.CipherSuiteName(st.CipherSuite), st.NegotiatedProtocol, len(st.PeerCertificates),
				leaf.Subject.CommonName, leaf.Issuer.CommonName, leaf.SerialNumber, leaf.NotAfter.Format(time.RFC3339), cn.leafHash,
				st.VerifiedChains[0][len(st.VerifiedChains[0])-1].Subject.CommonName, len(st.VerifiedChains[0]), strings.TrimSpace(string(body)))
		}
		_, _, ttfb, _, err := cn.get(c.sni, "/ping")
		if err != nil {
			fatal(err)
		}
		fullD = append(fullD, time.Since(t0))
		tcpD, hsD = append(tcpD, cn.tcpDur), append(hsD, cn.hsDur)
		_ = ttfb
		cn.Close()
	}
	cn, err := c.dial()
	if err != nil {
		fatal(err)
	}
	for i := 0; i < *req; i++ {
		_, _, ttfb, _, err := cn.get(c.sni, "/ping")
		if err != nil {
			fatal(err)
		}
		warm = append(warm, ttfb)
	}
	row := func(label string, d []time.Duration) {
		fmt.Printf("%-34s n=%-4d p50=%s ms p95=%s ms p99=%s ms\n", label, len(d), ms(pct(d, .5)), ms(pct(d, .95)), ms(pct(d, .99)))
	}
	row("tcp connect", tcpD)
	row("TLS 1.3 handshake", hsD)
	row("fresh conn: connect to full reply", fullD)
	row("warm conn: request to first byte", warm)
}

// bulk: download or upload throughput over c parallel connections.
func cmdBulk(args []string) {
	var c common
	fs := flag.NewFlagSet("bulk", flag.ExitOnError)
	c.flags(fs)
	size := fs.Int64("bytes", 512<<20, "bytes per connection")
	par := fs.Int("c", 1, "parallel connections")
	up := fs.Bool("up", false, "upload instead of download")
	fs.Parse(args)
	var wg sync.WaitGroup
	t0 := time.Now()
	for i := 0; i < *par; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			cn, err := c.dial()
			if err != nil {
				fmt.Println("dial:", err)
				return
			}
			defer cn.Close()
			if *up {
				fmt.Fprintf(cn, "POST /up HTTP/1.1\r\nHost: %s\r\nContent-Length: %d\r\n\r\n", c.sni, *size)
				buf := make([]byte, 64<<10)
				for left := *size; left > 0; {
					k := min(int64(len(buf)), left)
					if _, err := cn.Write(buf[:k]); err != nil {
						fmt.Println("write:", err)
						return
					}
					left -= k
				}
				res, err := http.ReadResponse(cn.br, nil)
				if err == nil {
					io.Copy(io.Discard, res.Body)
				}
				return
			}
			if _, n, _, _, err := cn.get(c.sni, fmt.Sprintf("/bulk?n=%d", *size)); err != nil || n != *size {
				fmt.Println("get:", n, err)
			}
		}()
	}
	wg.Wait()
	el := time.Since(t0)
	tot := float64(*size) * float64(*par)
	fmt.Printf("%d conn x %d MiB in %.2f s = %.1f MiB/s (%.0f Mbit/s)\n", *par, *size>>20, el.Seconds(), tot/(1<<20)/el.Seconds(), tot*8/1e6/el.Seconds())
}

// idle: hold N established TLS connections that carry no traffic; print READY so a script can sample memory.
func cmdIdle(args []string) {
	var c common
	fs := flag.NewFlagSet("idle", flag.ExitOnError)
	c.flags(fs)
	n := fs.Int("n", 1000, "connections")
	hold := fs.Duration("hold", 20*time.Second, "how long to hold them")
	mode := fs.String("mode", "full", "full: TLS handshake completed; tcp: connected but no ClientHello sent")
	fs.Parse(args)
	var ok, bad atomic.Int64
	var mu sync.Mutex
	var keep []net.Conn
	sem := make(chan struct{}, 100)
	var wg sync.WaitGroup
	t0 := time.Now()
	for i := 0; i < *n; i++ {
		sem <- struct{}{}
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			var cn net.Conn
			var err error
			if *mode == "tcp" {
				cn, err = net.Dial("tcp", c.addr)
			} else {
				var x *conn
				x, err = c.dial()
				if x != nil {
					cn = x.Conn
				}
			}
			if err != nil {
				bad.Add(1)
				return
			}
			ok.Add(1)
			mu.Lock()
			keep = append(keep, cn)
			mu.Unlock()
		}()
	}
	wg.Wait()
	fmt.Printf("READY mode=%s established=%d failed=%d in %.1f s\n", *mode, ok.Load(), bad.Load(), time.Since(t0).Seconds())
	time.Sleep(*hold)
	for _, cn := range keep {
		cn.Close()
	}
}

// active: N connections that each download continuously.
func cmdActive(args []string) {
	var c common
	fs := flag.NewFlagSet("active", flag.ExitOnError)
	c.flags(fs)
	n := fs.Int("n", 100, "connections")
	secs := fs.Int("secs", 15, "run time")
	chunk := fs.Int64("bytes", 64<<20, "bytes per request")
	fs.Parse(args)
	var total, started atomic.Int64
	stop := time.Now().Add(time.Duration(*secs) * time.Second)
	var wg sync.WaitGroup
	for i := 0; i < *n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			cn, err := c.dial()
			if err != nil {
				return
			}
			defer cn.Close()
			started.Add(1)
			for time.Now().Before(stop) {
				_, k, _, _, err := cn.get(c.sni, fmt.Sprintf("/bulk?n=%d", *chunk))
				total.Add(k)
				if err != nil {
					return
				}
			}
		}()
	}
	for started.Load() < int64(*n) && time.Now().Before(stop) {
		time.Sleep(100 * time.Millisecond)
	}
	fmt.Printf("READY active=%d\n", started.Load())
	t0 := time.Now()
	wg.Wait()
	fmt.Printf("%d streams moved %.0f MiB, %.1f MiB/s aggregate\n", *n, float64(total.Load())/(1<<20), float64(total.Load())/(1<<20)/time.Since(t0).Seconds())
}

// watch: continuity across certificate renewal and renewal failure.
func cmdWatch(args []string) {
	var c common
	fs := flag.NewFlagSet("watch", flag.ExitOnError)
	c.flags(fs)
	secs := fs.Int("secs", 120, "duration")
	rate := fs.Int("rate", 10, "new connections per second")
	fs.Parse(args)
	type bin struct {
		ok, bad int
		serials map[string]int
		firstEr string
	}
	var mu sync.Mutex
	bins := map[int]*bin{}
	t0 := time.Now()
	rec := func(serial string, err error) {
		s := int(time.Since(t0).Seconds())
		mu.Lock()
		b := bins[s]
		if b == nil {
			b = &bin{serials: map[string]int{}}
			bins[s] = b
		}
		if err != nil {
			b.bad++
			if b.firstEr == "" {
				b.firstEr = err.Error()
			}
		} else {
			b.ok++
			b.serials[serial]++
		}
		mu.Unlock()
	}
	end := time.Now().Add(time.Duration(*secs) * time.Second)
	var wg sync.WaitGroup
	// long stream: one response that lasts the whole run
	wg.Add(1)
	go func() {
		defer wg.Done()
		cn, err := c.dial()
		if err != nil {
			fmt.Println("stream: dial failed:", err)
			return
		}
		defer cn.Close()
		serial := fmt.Sprintf("%x", cn.ConnectionState().PeerCertificates[0].SerialNumber)[:12]
		fmt.Printf("[%5.1fs] long stream started on certificate %s\n", time.Since(t0).Seconds(), serial)
		fmt.Fprintf(cn, "GET /hold?secs=%d&ms=200 HTTP/1.1\r\nHost: %s\r\n\r\n", *secs, c.sni)
		res, err := http.ReadResponse(cn.br, nil)
		if err != nil {
			fmt.Println("stream:", err)
			return
		}
		lines := 0
		sc := bufio.NewScanner(res.Body)
		for sc.Scan() {
			lines++
		}
		fmt.Printf("[%5.1fs] long stream ended: %d lines, err=%v (expected about %d lines)\n", time.Since(t0).Seconds(), lines, sc.Err(), *secs*5)
	}()
	// one persistent keep-alive connection
	wg.Add(1)
	go func() {
		defer wg.Done()
		cn, err := c.dial()
		if err != nil {
			fmt.Println("persistent: dial failed:", err)
			return
		}
		defer cn.Close()
		n, bad := 0, 0
		for time.Now().Before(end) {
			if _, _, _, _, err := cn.get(c.sni, "/ping"); err != nil {
				bad++
				fmt.Printf("[%5.1fs] persistent conn error: %v\n", time.Since(t0).Seconds(), err)
				break
			}
			n++
			time.Sleep(250 * time.Millisecond)
		}
		fmt.Printf("[%5.1fs] persistent conn: %d requests, %d errors\n", time.Since(t0).Seconds(), n, bad)
	}()
	tk := time.NewTicker(time.Second / time.Duration(*rate))
	var cw sync.WaitGroup
	for time.Now().Before(end) {
		<-tk.C
		cw.Add(1)
		go func() {
			defer cw.Done()
			cn, err := c.dial()
			if err != nil {
				rec("", err)
				return
			}
			defer cn.Close()
			serial := fmt.Sprintf("%x", cn.ConnectionState().PeerCertificates[0].SerialNumber)[:12]
			_, _, _, _, err = cn.get(c.sni, "/ping")
			rec(serial, err)
		}()
	}
	cw.Wait()
	wg.Wait()
	var ks []int
	for k := range bins {
		ks = append(ks, k)
	}
	sort.Ints(ks)
	var last string
	for _, k := range ks {
		b := bins[k]
		var sers []string
		for s := range b.serials {
			sers = append(sers, s)
		}
		sort.Strings(sers)
		line := fmt.Sprintf("ok=%d bad=%d serials=%v %s", b.ok, b.bad, sers, b.firstEr)
		if k%10 == 0 || line[:strings.Index(line, " serials")] != last {
			fmt.Printf("t=%3ds %s\n", k, line)
		}
		last = line[:strings.Index(line, " serials")]
	}
	_ = json.Marshal
}

func newReader(c io.Reader) *bufio.Reader { return bufio.NewReaderSize(c, 32<<10) }
