package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/acme"
)

// rtLog wraps the ACME HTTP transport and records every request: this is the round trip count and the
// per step timing that experiment 1 reports.
type rtLog struct {
	base  http.RoundTripper
	mu    sync.Mutex
	phase string
	rows  []rtRow
}

type rtRow struct {
	Phase  string
	Method string
	Path   string
	Status int
	Dur    time.Duration
}

func (r *rtLog) RoundTrip(q *http.Request) (*http.Response, error) {
	t0 := time.Now()
	res, err := r.base.RoundTrip(q)
	row := rtRow{Phase: r.phase, Method: q.Method, Path: q.URL.Path, Dur: time.Since(t0)}
	if res != nil {
		row.Status = res.StatusCode
	}
	r.mu.Lock()
	r.rows = append(r.rows, row)
	r.mu.Unlock()
	return res, err
}

func (r *rtLog) setPhase(p string) { r.mu.Lock(); r.phase = p; r.mu.Unlock() }

func (r *rtLog) summary() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	var sb strings.Builder
	var total time.Duration
	phases := map[string][2]int64{}
	var order []string
	for _, x := range r.rows {
		fmt.Fprintf(&sb, "  %-14s %-4s %-28s %d %6.1f ms\n", x.Phase, x.Method, x.Path, x.Status, x.Dur.Seconds()*1000)
		total += x.Dur
		p, ok := phases[x.Phase]
		if !ok {
			order = append(order, x.Phase)
		}
		phases[x.Phase] = [2]int64{p[0] + 1, p[1] + x.Dur.Milliseconds()}
	}
	fmt.Fprintf(&sb, "  %d HTTP round trips, %.1f ms inside HTTP calls\n", len(r.rows), total.Seconds()*1000)
	for _, p := range order {
		fmt.Fprintf(&sb, "  phase %-14s %d requests\n", p, phases[p][0])
	}
	return sb.String()
}

// issuer drives one ACME order for one name.
type issuer struct {
	dir        string // state directory
	directory  string
	name       string
	challenge  string // dns01 | alpn01
	challtest  string // management URL of the test DNS server (dns01)
	httpc      *http.Client
	log        *rtLog
	alpn       *sync.Map // name -> *tls.Certificate, consulted by the TLS listener (alpn01)
	pollEvery  time.Duration
	accountKey *ecdsa.PrivateKey
}

func newIssuer(dir, directory, name, challenge, challtest string, roots *x509.CertPool, alpn *sync.Map) (*issuer, error) {
	l := &rtLog{base: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}}}
	i := &issuer{dir: dir, directory: directory, name: name, challenge: challenge, challtest: challtest,
		httpc: &http.Client{Transport: l, Timeout: 30 * time.Second}, log: l, alpn: alpn, pollEvery: 250 * time.Millisecond}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	k, err := loadOrCreateKey(filepath.Join(dir, "account.key"))
	if err != nil {
		return nil, err
	}
	i.accountKey = k
	return i, nil
}

func loadOrCreateKey(path string) (*ecdsa.PrivateKey, error) {
	if b, err := os.ReadFile(path); err == nil {
		blk, _ := pem.Decode(b)
		if blk == nil {
			return nil, errors.New("bad key pem")
		}
		return x509.ParseECPrivateKey(blk.Bytes)
	}
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	der, _ := x509.MarshalECPrivateKey(k)
	return k, writeAtomic(path, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}), 0o600)
}

func writeAtomic(path string, b []byte, mode os.FileMode) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, mode); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// issue runs the full order and returns the chain (leaf first) and the new certificate key.
func (i *issuer) issue(ctx context.Context) (chain [][]byte, key *ecdsa.PrivateKey, err error) {
	i.log.mu.Lock()
	i.log.rows = nil
	i.log.mu.Unlock()
	t0 := time.Now()
	c := &acme.Client{DirectoryURL: i.directory, Key: i.accountKey, HTTPClient: i.httpc, UserAgent: "gateway-g0-spike"}
	step := func(name string) {
		i.log.setPhase(name)
		log.Printf("acme: %s (+%dms)", name, time.Since(t0).Milliseconds())
	}

	step("directory")
	if _, err := c.Discover(ctx); err != nil {
		return nil, nil, fmt.Errorf("directory: %w", err)
	}
	step("account")
	if _, err := c.Register(ctx, &acme.Account{Contact: []string{"mailto:spike@example.test"}}, acme.AcceptTOS); err != nil && !errors.Is(err, acme.ErrAccountAlreadyExists) {
		return nil, nil, fmt.Errorf("register: %w", err)
	}
	step("order")
	order, err := c.AuthorizeOrder(ctx, acme.DomainIDs(i.name))
	if err != nil {
		return nil, nil, fmt.Errorf("order: %w", err)
	}
	for _, au := range order.AuthzURLs {
		if err := i.authorize(ctx, c, au, step); err != nil {
			return nil, nil, err
		}
	}
	step("wait-ready")
	for {
		o, err := c.GetOrder(ctx, order.URI)
		if err != nil {
			return nil, nil, fmt.Errorf("get order: %w", err)
		}
		if o.Status == acme.StatusReady {
			if o.FinalizeURL != "" {
				order.FinalizeURL = o.FinalizeURL
			}
			break
		}
		if o.Status == acme.StatusInvalid {
			return nil, nil, errors.New("order invalid")
		}
		if err := sleepCtx(ctx, i.pollEvery); err != nil {
			return nil, nil, err
		}
	}
	step("finalize")
	key, err = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	csr, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{Subject: pkix.Name{CommonName: i.name}, DNSNames: []string{i.name}}, key)
	if err != nil {
		return nil, nil, err
	}
	// CreateCertFromOrder (not CreateOrderCert): Pebble answers finalize with "processing" and no Location header,
	// so the library needs the order URL to poll. Polling honours the CA's Retry-After.
	chain, _, err = c.CreateCertFromOrder(ctx, order, csr, true)
	if err != nil {
		return nil, nil, fmt.Errorf("finalize: %w", err)
	}
	_ = writeAtomic(filepath.Join(i.dir, "order.url"), []byte(order.URI+"\n"), 0o600)
	log.Printf("acme: issued in %d ms\n%s", time.Since(t0).Milliseconds(), i.log.summary())
	return chain, key, nil
}

func (i *issuer) authorize(ctx context.Context, c *acme.Client, url string, step func(string)) error {
	step("authz")
	az, err := c.GetAuthorization(ctx, url)
	if err != nil {
		return fmt.Errorf("authz: %w", err)
	}
	if az.Status == acme.StatusValid {
		return nil
	}
	want := map[string]string{"dns01": "dns-01", "alpn01": "tls-alpn-01"}[i.challenge]
	var ch *acme.Challenge
	for _, x := range az.Challenges {
		if x.Type == want {
			ch = x
		}
	}
	if ch == nil {
		return fmt.Errorf("no %s challenge offered", want)
	}
	step("provision-" + i.challenge)
	switch i.challenge {
	case "dns01":
		val, err := c.DNS01ChallengeRecord(ch.Token)
		if err != nil {
			return err
		}
		host := "_acme-challenge." + i.name + "."
		if err := i.dnsSet(ctx, "/set-txt", host, val); err != nil {
			return err
		}
		defer i.dnsSet(context.Background(), "/clear-txt", host, "")
	case "alpn01":
		cert, err := c.TLSALPN01ChallengeCert(ch.Token, i.name)
		if err != nil {
			return err
		}
		i.alpn.Store(i.name, &cert)
		defer i.alpn.Delete(i.name)
	}
	step("accept-" + i.challenge)
	if _, err := c.Accept(ctx, ch); err != nil {
		return fmt.Errorf("accept: %w", err)
	}
	step("poll-authz")
	for {
		az, err := c.GetAuthorization(ctx, url)
		if err != nil {
			return err
		}
		switch az.Status {
		case acme.StatusValid:
			return nil
		case acme.StatusInvalid, acme.StatusDeactivated, acme.StatusExpired, acme.StatusRevoked:
			for _, x := range az.Challenges {
				if x.Error != nil {
					return fmt.Errorf("authz %s: %v", az.Status, x.Error)
				}
			}
			return fmt.Errorf("authz %s", az.Status)
		}
		if err := sleepCtx(ctx, i.pollEvery); err != nil {
			return err
		}
	}
}

func (i *issuer) dnsSet(ctx context.Context, path, host, value string) error {
	body, _ := json.Marshal(map[string]string{"host": host, "value": value})
	q, _ := http.NewRequestWithContext(ctx, "POST", i.challtest+path, bytes.NewReader(body))
	t0 := time.Now()
	res, err := (&http.Client{Timeout: 10 * time.Second}).Do(q)
	if err != nil {
		return err
	}
	res.Body.Close()
	log.Printf("dns: %s %s -> %d (%d ms, test DNS server, not an ACME round trip)", path, host, res.StatusCode, time.Since(t0).Milliseconds())
	return nil
}

func sleepCtx(ctx context.Context, d time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(d):
		return nil
	}
}
