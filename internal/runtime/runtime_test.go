package runtime

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func testConfig(t *testing.T) Config {
	t.Helper()
	d := t.TempDir()
	a := filepath.Join(d, "admin")
	p := filepath.Join(d, "password")
	for _, path := range []string{a, p} {
		if err := os.WriteFile(path, []byte("fixture-secret-0123456789"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	return Config{Origin: "https://lemonade.home.arpa:8443", Upstream: "http://127.0.0.1:13305", AdminKeyFile: a, PasswordFile: p, Username: "admin", TLS: "internal"}
}
func TestRejectConfigurationInjection(t *testing.T) {
	base := testConfig(t)
	for _, origin := range []string{"https://example.test:8443\n{ admin :2019 }", "https://user:pw@host:8443", "http://example.test:8443", "https://example.test:8443/path"} {
		c := base
		c.Origin = origin
		if c.Validate() == nil {
			t.Fatalf("accepted invalid origin %q", origin)
		}
	}
	for _, u := range []string{"http://192.168.1.1:13305", "http://127.0.0.1:13305/?x=1", "http://user:pw@127.0.0.1:13305"} {
		c := base
		c.Upstream = u
		if c.Validate() == nil {
			t.Fatalf("accepted invalid upstream %q", u)
		}
	}
}
func TestInitProtectsExistingIdentity(t *testing.T) {
	c := testConfig(t)
	state := filepath.Join(t.TempDir(), "state")
	if err := Init(state, c); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(filepath.Join(state, "signing-key"))
	if err != nil {
		t.Fatal(err)
	}
	if err = Init(state, c); err == nil {
		t.Fatal("overwrote existing configuration")
	}
	after, _ := os.ReadFile(filepath.Join(state, "signing-key"))
	if string(before) != string(after) {
		t.Fatal("rotated signing key during repeated init")
	}
	for _, name := range []string{"config.json", "signing-key"} {
		info, _ := os.Stat(filepath.Join(state, name))
		if info.Mode().Perm() != 0600 {
			t.Fatalf("unsafe mode for %s", name)
		}
	}
	got, err := Load(state)
	if err != nil || got.Origin != c.Origin {
		t.Fatal("configuration round trip failed", err)
	}
}
func TestCaddyCredentialOrderAndBoundaries(t *testing.T) {
	c := testConfig(t)
	s, err := Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	machine := strings.Index(s, "handle @machine")
	browser := strings.Index(s, "authorize with browser")
	if machine < 0 || browser < machine {
		t.Fatal("machine credentials can fall back to browser")
	}
	for _, want := range []string{"admin off", "max_header_size 8KB", "max_size 65536", "set token sources cookie", "disable auth redirect", "tls internal", "request_header -X-Lemongate-Mode", "unix//state/run/adapter.sock", "cookie guess domain disabled", "crypto default token lifetime 43200", "cookie lifetime 43200"} {
		if !strings.Contains(s, want) {
			t.Fatalf("missing boundary %q", want)
		}
	}
	if strings.Contains(s, "fixture-secret") {
		t.Fatal("generated config embeds bootstrap/upstream secret")
	}
}
func TestFederationRequiresExplicitAdmission(t *testing.T) {
	c := testConfig(t)
	c.Federation = &Federation{Driver: "generic", Issuer: "https://id.example.test/realms/ai", ClientID: "lemongate", ClientSecretFile: "/secrets/client"}
	if c.Validate() == nil {
		t.Fatal("unrestricted federation admitted")
	}
	c.Federation.AllowedSubjects = []string{"immutable-owner-123"}
	if err := c.Validate(); err != nil {
		t.Fatal(err)
	}
	s, err := Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(s, "match sub \"immutable-owner-123\"") || !strings.Contains(s, "match origin external") {
		t.Fatal("federation admission transform absent")
	}
}
func TestPublicCARejectsKeys(t *testing.T) {
	state := t.TempDir()
	_, p := Paths(state)
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte("-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := PublicCA(state); err == nil {
		t.Fatal("exported private material")
	}
}
func TestLogRedactsSplitSecrets(t *testing.T) {
	var out strings.Builder
	w := redactedLog{dst: &out, secrets: []string{"bootstrap-secret"}}
	_, _ = w.Write([]byte("log bootstrap-"))
	_, _ = w.Write([]byte("secret done\n"))
	if strings.Contains(out.String(), "bootstrap-secret") || !strings.Contains(out.String(), "[redacted]") {
		t.Fatal("secret logging", out.String())
	}
	_, _ = w.Write([]byte(strings.Repeat("x", 70000) + "\n"))
	if len(out.String()) > 1000 {
		t.Fatal("oversized child log retained")
	}
}
func TestExternalTLSStaysLoopback(t *testing.T) {
	c := testConfig(t)
	c.TLS = "external"
	s, e := Caddyfile("/state", c, strings.Repeat("a", 64))
	if e != nil {
		t.Fatal(e)
	}
	if !strings.Contains(s, "bind 127.0.0.1") || !strings.Contains(s, "http://lemonade.home.arpa:8080") {
		t.Fatal("external HTTP listener not isolated")
	}
}
func TestChildEnvironmentDropsImplicitProxies(t *testing.T) {
	got := safeEnvironment([]string{"HTTPS_PROXY=secret", "http_proxy=secret", "All_Proxy=secret", "AUTHP_ADMIN_SECRET=old", "LEMONGATE_ALIASES=bad", "PATH=/bin"})
	if len(got) != 1 || got[0] != "PATH=/bin" {
		t.Fatal("unsafe child environment")
	}
}
func TestPortalExposesOnlyReviewedLoginSurface(t *testing.T) {
	c := testConfig(t)
	s, e := Caddyfile("/state", c, strings.Repeat("a", 64))
	if e != nil {
		t.Fatal(e)
	}
	guard := strings.Index(s, "respond @unused_portal_path")
	auth := strings.Index(s, "authenticate with lemongate")
	if guard < 0 || auth < guard {
		t.Fatal("portal surface guard runs too late")
	}
	if strings.Contains(s, "not path /auth/*") {
		t.Fatal("unbounded portal surface")
	}
}

func TestFederationRejectsEmailAdmission(t *testing.T) {
	c := testConfig(t)
	c.Federation = &Federation{Driver: "generic", Issuer: "https://id.example.test", ClientID: "lemongate", ClientSecretFile: "/secrets/oauth", AllowedEmails: []string{"owner@example.test"}}
	if c.Validate() == nil {
		t.Fatal("email-only issuer can grant admin")
	}
	c.Federation.AllowedSubjects = []string{"immutable-owner-123"}
	if c.Validate() == nil {
		t.Fatal("mixed email admission remains enabled")
	}
	c.Federation.AllowedEmails = nil
	if err := c.Validate(); err != nil {
		t.Fatal(err)
	}
	text, err := Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	strip := strings.Index(text, "action delete roles")
	grant := strings.Index(text, "action add role lemongate/admin")
	if strip < 0 || grant < strip || strings.Contains(text, "match email") {
		t.Fatal("upstream role/email can bypass subject admission")
	}
	c.Federation.Driver = "gitlab"
	text, err = Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(text, "driver generic") || !strings.Contains(text, "match sub \"immutable-owner-123\"") {
		t.Fatal("GitLab must preserve OIDC immutable sub, not profile URL")
	}
}

func TestFederationNativeAdapt(t *testing.T) {
	binary := os.Getenv("LEMONGATE_AUTHCRUNCH_TEST")
	if binary == "" {
		t.Skip("set LEMONGATE_AUTHCRUNCH_TEST to a reviewed AuthCrunch executable")
	}
	c := testConfig(t)
	c.Federation = &Federation{Driver: "generic", Issuer: "https://id.example.test", ClientID: "lemongate", ClientSecretFile: "/secrets/oauth", AllowedSubjects: []string{"immutable-owner-123"}}
	config, e := Caddyfile(t.TempDir(), c, strings.Repeat("a", 64))
	if e != nil {
		t.Fatal(e)
	}
	path := filepath.Join(t.TempDir(), "Caddyfile")
	if e = os.WriteFile(path, []byte(config), 0600); e != nil {
		t.Fatal(e)
	}
	cmd := exec.Command(binary, "adapt", "--adapter", "caddyfile", "--config", path)
	cmd.Env = append(safeEnvironment(os.Environ()), "LEMONGATE_OAUTH_SECRET=synthetic-oauth-secret-0123456789")
	b, e := cmd.Output()
	if e != nil {
		t.Fatal("native AuthCrunch rejected federation configuration")
	}
	if !strings.Contains(string(b), "exact match sub immutable-owner-123") || !strings.Contains(string(b), "no exact match origin local") || !strings.Contains(string(b), "action delete roles") {
		t.Fatal("native transform semantics do not establish subject/role boundary")
	}
}

func TestAliasesValidateAsExactDistinctOrigins(t *testing.T) {
	c := testConfig(t)
	for _, aliases := range [][]string{
		{c.Origin}, {"https://LEMONADE.home.arpa:8443"},
		{"https://192.0.2.10:9443\n{ admin :2019 }"}, {"https://*.home.arpa:8443"},
		{"https://0.0.0.0:8443"}, {"https://192.0.2.10:9443/"},
	} {
		c.Aliases = aliases
		if c.Validate() == nil {
			t.Fatalf("accepted unsafe aliases %q", aliases)
		}
	}
	c.Origin = "https://example.test"
	c.Aliases = []string{"https://example.test:443"}
	if c.Validate() == nil {
		t.Fatal("default-port alias duplicates primary")
	}
	c.Aliases = []string{"https://192.0.2.10:9443"}
	for _, mode := range []string{"acme", "external"} {
		c.TLS = mode
		if c.Validate() == nil {
			t.Fatalf("unqualified alias TLS mode %q accepted", mode)
		}
	}
}

func TestAliasSitesRetainOwnLoginAndOriginBoundaries(t *testing.T) {
	c := testConfig(t)
	c.Origin = "https://LOCALHOST:9443"
	c.Aliases = []string{"https://127.0.0.1:9443", "https://127.0.0.1:9553"}
	text, err := Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range c.Origins() {
		if !strings.Contains(text, "set auth url "+q(value+"/auth/")) ||
			!strings.Contains(text, "request_header X-Lemongate-Origin "+q(value)) ||
			!strings.Contains(text, "not header Origin "+q(value)) {
			t.Fatalf("alias %s lacks a fixed login or same-origin boundary", value)
		}
	}
	if guard, auth := strings.Index(text, "respond @wrong_authority"), strings.Index(text, "authenticate with lemongate"); guard < 0 || guard > auth {
		t.Fatal("full authority must be checked before the login handler")
	}
	if strings.Count(text, "respond \"Unknown host\" 421") != 2 {
		t.Fatal("unknown HTTP hosts must be rejected on both configured ports")
	}
	if strings.Count(text, "local identity store localdb") != 1 || strings.Count(text, "authentication portal lemongate") != 1 {
		t.Fatal("aliases must share one identity store and login service")
	}
	for _, value := range []string{"https://localhost:9443", "https://127.0.0.1:9443", "https://127.0.0.1:9553"} {
		if !strings.Contains(text, value+" {\n tls internal\n bind 127.0.0.1") {
			t.Fatalf("loopback alias %s is not loopback-bound", value)
		}
	}
}

func TestSeparateHTTPSListenerRetainsPublicOriginBoundaries(t *testing.T) {
	c := testConfig(t)
	c.Origin = "https://gateway.example.test"
	c.Aliases = []string{"https://gateway.example.test:8443", "https://127.0.0.1:8443"}
	c.ListenPort = 9443
	text, err := Caddyfile("/state", c, strings.Repeat("a", 64))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(text, "%!") {
		t.Fatal("invalid template arguments")
	}
	if strings.Count(text, "https://gateway.example.test:9443") != 1 || !strings.Contains(text, "https://127.0.0.1:9443") {
		t.Fatal("origins were not grouped on the backend listener")
	}
	for _, value := range c.Origins() {
		if !strings.Contains(text, "set auth url "+q(value+"/auth/")) || !strings.Contains(text, "request_header X-Lemongate-Origin "+q(value)) || !strings.Contains(text, "not header Origin "+q(value)) {
			t.Fatalf("lost public boundary %s", value)
		}
	}
	if strings.Count(text, "respond \"Unknown host\" 421") != 1 {
		t.Fatal("unexpected listener opened")
	}
	binary := os.Getenv("LEMONGATE_AUTHCRUNCH_TEST")
	if binary != "" {
		path := filepath.Join(t.TempDir(), "Caddyfile")
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
		if out, err := exec.Command(binary, "adapt", "--config", path, "--adapter", "caddyfile").CombinedOutput(); err != nil {
			t.Fatalf("native adapter rejected grouped origins: %v\n%s", err, out)
		}
	}
}

func TestListenPortValidation(t *testing.T) {
	c := testConfig(t)
	for _, port := range []int{-1, 65536} {
		c.ListenPort = port
		if c.Validate() == nil {
			t.Fatalf("accepted listen port %d", port)
		}
	}
	c.ListenPort = 8443
	for _, mode := range []string{"acme", "external"} {
		c.TLS = mode
		if c.Validate() == nil {
			t.Fatalf("accepted listener override for %s", mode)
		}
	}
}
