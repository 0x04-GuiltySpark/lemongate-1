// Package runtime owns LemonGate configuration and child processes.
package runtime

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/Streaming-Tech/lemongate/internal/origin"
)

type Config struct {
	Origin       string      `json:"origin"`
	ListenPort   int         `json:"listen_port,omitempty"`
	Aliases      []string    `json:"aliases,omitempty"`
	Upstream     string      `json:"upstream"`
	AdminKeyFile string      `json:"admin_key_file"`
	PasswordFile string      `json:"password_file,omitempty"`
	PasswordHash string      `json:"password_hash,omitempty"`
	Username     string      `json:"username"`
	TLS          string      `json:"tls"` // internal, acme, or external (HTTP behind TLS)
	Federation   *Federation `json:"federation,omitempty"`
}

type Federation struct {
	Driver           string   `json:"driver"` // generic OIDC or gitlab
	Issuer           string   `json:"issuer"`
	ClientID         string   `json:"client_id"`
	ClientSecretFile string   `json:"client_secret_file"`
	AllowedEmails    []string `json:"allowed_emails,omitempty"` // rejected: an email is not an immutable identity
	AllowedSubjects  []string `json:"allowed_subjects"`
}

func (c Config) Validate() error {
	if c.ListenPort < 0 || c.ListenPort > 65535 {
		return errors.New("listen_port must be 0 or a port from 1 to 65535")
	}
	if c.ListenPort != 0 && c.TLS != "internal" {
		return errors.New("listen_port requires internal HTTPS")
	}
	if len(c.Aliases) > 16 {
		return errors.New("at most 16 origin aliases are supported")
	}
	seen := make(map[string]bool)
	for _, value := range append([]string{c.Origin}, c.Aliases...) {
		normal, err := origin.Normalize(value)
		if err != nil {
			return err
		}
		if seen[normal] {
			return errors.New("duplicate configured HTTPS origin")
		}
		seen[normal] = true
	}
	if len(c.Aliases) > 0 && c.TLS != "internal" {
		return errors.New("origin aliases require internal TLS")
	}
	v, err := url.Parse(c.Upstream)
	if err != nil || v.Scheme != "http" || v.Host == "" || v.User != nil || v.Path != "" || v.RawQuery != "" || v.Fragment != "" {
		return errors.New("upstream must be an HTTP origin without path or credentials")
	}
	ip := net.ParseIP(v.Hostname())
	if v.Hostname() != "localhost" && (ip == nil || !ip.IsLoopback()) {
		return errors.New("upstream must be a loopback address")
	}
	paths := []string{c.AdminKeyFile}
	if c.PasswordHash != "" {
		if !importedBrowserHash.MatchString(c.PasswordHash) {
			return errors.New("unsupported browser password hash")
		}
	} else {
		paths = append(paths, c.PasswordFile)
	}
	for _, p := range paths {
		if !filepath.IsAbs(p) || strings.ContainsAny(p, "\r\n") {
			return errors.New("secret files must use absolute paths")
		}
	}
	if c.Username == "" || strings.ContainsAny(c.Username, " \r\n\t{}\"") {
		return errors.New("invalid username")
	}
	if c.TLS != "internal" && c.TLS != "acme" && c.TLS != "external" {
		return errors.New("tls must be internal, acme or external")
	}
	if f := c.Federation; f != nil {
		if f.Driver != "generic" && f.Driver != "gitlab" {
			return errors.New("federation driver must be generic or gitlab")
		}
		i, e := url.Parse(f.Issuer)
		if e != nil || i.Scheme != "https" || i.Host == "" || i.User != nil || i.RawQuery != "" || i.Fragment != "" {
			return errors.New("federation issuer must be HTTPS")
		}
		if f.ClientID == "" || !filepath.IsAbs(f.ClientSecretFile) || len(f.AllowedSubjects) == 0 || len(f.AllowedEmails) != 0 {
			return errors.New("federation requires client ID, secret file and explicit immutable allowed_subjects (email admission is unsupported)")
		}
		for _, subject := range f.AllowedSubjects {
			if subject == "" || len(subject) > 512 || strings.TrimSpace(subject) != subject || strings.ContainsAny(subject, "{}\r\n\x00") {
				return errors.New("invalid immutable subject")
			}
		}
	}
	return nil
}

// Origins returns the canonical primary origin followed by explicit aliases.
// Callers must validate the configuration before using this list.
func (c Config) Origins() []string {
	origins := make([]string, 0, len(c.Aliases)+1)
	for _, value := range append([]string{c.Origin}, c.Aliases...) {
		normal, _ := origin.Normalize(value)
		origins = append(origins, normal)
	}
	return origins
}

func Paths(state string) (socket, ca string) {
	return filepath.Join(state, "run", "adapter.sock"), filepath.Join(state, "data", "caddy", "pki", "authorities", "local", "root.crt")
}

func Init(state string, c Config) error {
	if err := c.Validate(); err != nil {
		return err
	}
	if err := os.MkdirAll(state, 0700); err != nil {
		return err
	}
	if err := os.Chmod(state, 0700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(state, ".run.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.New("another runtime or setup owns this state")
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	if _, err := os.Stat(filepath.Join(state, "config.json")); err == nil {
		return errors.New("configuration already exists; refusing to overwrite")
	} else if !os.IsNotExist(err) {
		return err
	}
	secretFiles := []string{c.AdminKeyFile}
	if c.PasswordHash == "" {
		secretFiles = append(secretFiles, c.PasswordFile)
	}
	for _, p := range secretFiles {
		if _, err := ReadSecret(p); err != nil {
			return err
		}
	}
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return err
	}
	signing, err := os.OpenFile(filepath.Join(state, "signing-key"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	if _, err = signing.Write([]byte(hex.EncodeToString(b))); err != nil {
		signing.Close()
		return err
	}
	if err = signing.Close(); err != nil {
		return err
	}
	data, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	f, err := os.OpenFile(filepath.Join(state, "config.json"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.Write(append(data, '\n'))
	return err
}
func Load(state string) (Config, error) {
	var c Config
	b, err := os.ReadFile(filepath.Join(state, "config.json"))
	if err != nil {
		return c, err
	}
	err = json.Unmarshal(b, &c)
	if err != nil {
		return c, err
	}
	return c, c.Validate()
}
func ReadSecret(path string) (string, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("read secret file: %w", err)
	}
	s := strings.TrimSuffix(strings.TrimSuffix(string(b), "\n"), "\r")
	if len(s) < 16 || strings.ContainsAny(s, "\r\n\x00") {
		return "", errors.New("secret must contain at least 16 characters on one line")
	}
	return s, nil
}
func PublicCA(state string) ([]byte, string, error) {
	_, p := Paths(state)
	b, e := os.ReadFile(p)
	if e != nil {
		return nil, "", e
	}
	block, rest := pem.Decode(b)
	if block == nil || block.Type != "CERTIFICATE" || len(strings.TrimSpace(string(rest))) != 0 {
		return nil, "", errors.New("invalid public CA certificate")
	}
	cert, e := x509.ParseCertificate(block.Bytes)
	if e != nil || !cert.IsCA {
		return nil, "", errors.New("invalid CA certificate")
	}
	sum := sha256.Sum256(cert.Raw)
	return pem.EncodeToMemory(block), hex.EncodeToString(sum[:]), nil
}
