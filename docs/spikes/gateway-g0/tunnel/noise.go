// Package tunnel is the G0 prototype of the R2 forwarder tunnel: a Noise IK secured, multiplexed,
// flow controlled byte-stream carrier. Throwaway code. It stands in for the Hydrangea Noise secure
// channel that G-W6 will specify; the frame layer (session.go) is the part that matters.
package tunnel

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"time"

	"github.com/flynn/noise"
)

var suite = noise.NewCipherSuite(noise.DH25519, noise.CipherChaChaPoly, noise.HashSHA256)

// Prologue binds the handshake to this protocol revision.
var Prologue = []byte("hydrangea-edge-g0/1")

// GenerateKey writes a new static key (hex private, newline) to path with mode 0600 and returns the public half in hex.
func GenerateKey(path string) (string, error) {
	kp, err := noise.DH25519.GenerateKeypair(rand.Reader)
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(path, []byte(hex.EncodeToString(kp.Private)+"\n"), 0o600); err != nil {
		return "", err
	}
	return hex.EncodeToString(kp.Public), nil
}

// LoadKey reads a key written by GenerateKey and derives the public half.
func LoadKey(path string) (noise.DHKey, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return noise.DHKey{}, err
	}
	priv, err := hex.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(priv) != 32 {
		return noise.DHKey{}, errors.New("bad key file")
	}
	pub, err := curvePublic(priv)
	if err != nil {
		return noise.DHKey{}, err
	}
	return noise.DHKey{Private: priv, Public: pub}, nil
}

func curvePublic(priv []byte) ([]byte, error) {
	// noise.DH25519 has no "derive public" helper; a keypair from a fixed random source reproduces it.
	kp, err := noise.DH25519.GenerateKeypair(&fixedReader{b: priv})
	if err != nil {
		return nil, err
	}
	return kp.Public, nil
}

type fixedReader struct{ b []byte }

func (f *fixedReader) Read(p []byte) (int, error) { return copy(p, f.b), nil }

func writeRecord(w io.Writer, b []byte) error {
	if len(b) > 65535 {
		return errors.New("record too large")
	}
	buf := make([]byte, 2+len(b))
	binary.BigEndian.PutUint16(buf, uint16(len(b)))
	copy(buf[2:], b)
	_, err := w.Write(buf)
	return err
}

func readRecord(r io.Reader) ([]byte, error) {
	var h [2]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	b := make([]byte, binary.BigEndian.Uint16(h[:]))
	_, err := io.ReadFull(r, b)
	return b, err
}

// secure holds the two transport cipher states after the handshake.
type secure struct {
	send, recv *noise.CipherState
	peer       []byte
}

// DialHandshake runs Noise IK as initiator (the gateway). It must already know the forwarder's static public key.
func DialHandshake(c net.Conn, static noise.DHKey, edgePub []byte) (*secure, error) {
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	defer c.SetDeadline(time.Time{})
	hs, err := noise.NewHandshakeState(noise.Config{CipherSuite: suite, Random: rand.Reader, Pattern: noise.HandshakeIK,
		Initiator: true, Prologue: Prologue, StaticKeypair: static, PeerStatic: edgePub})
	if err != nil {
		return nil, err
	}
	m1, _, _, err := hs.WriteMessage(nil, nil)
	if err != nil {
		return nil, err
	}
	if err := writeRecord(c, m1); err != nil {
		return nil, err
	}
	m2, err := readRecord(c)
	if err != nil {
		return nil, err
	}
	_, cs0, cs1, err := hs.ReadMessage(nil, m2)
	if err != nil {
		return nil, err
	}
	return &secure{send: cs0, recv: cs1, peer: edgePub}, nil
}

// AcceptHandshake runs Noise IK as responder (the forwarder). allowed returns whether the initiator's static key is authorised.
func AcceptHandshake(c net.Conn, static noise.DHKey, allowed func(pub []byte) bool) (*secure, error) {
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	defer c.SetDeadline(time.Time{})
	hs, err := noise.NewHandshakeState(noise.Config{CipherSuite: suite, Random: rand.Reader, Pattern: noise.HandshakeIK,
		Initiator: false, Prologue: Prologue, StaticKeypair: static})
	if err != nil {
		return nil, err
	}
	m1, err := readRecord(c)
	if err != nil {
		return nil, err
	}
	if _, _, _, err := hs.ReadMessage(nil, m1); err != nil {
		return nil, err
	}
	peer := hs.PeerStatic()
	if !allowed(peer) {
		return nil, fmt.Errorf("unauthorised static key %x", peer[:4])
	}
	m2, cs0, cs1, err := hs.WriteMessage(nil, nil)
	if err != nil {
		return nil, err
	}
	if err := writeRecord(c, m2); err != nil {
		return nil, err
	}
	return &secure{send: cs1, recv: cs0, peer: peer}, nil
}
