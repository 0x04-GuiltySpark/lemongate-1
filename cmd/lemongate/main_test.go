package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	app "github.com/Streaming-Tech/lemongate/internal/runtime"
)

func TestCLIExplicitAndDiscoveredOrigins(t *testing.T) {
	root := t.TempDir()
	admin, password := filepath.Join(root, "admin"), filepath.Join(root, "password")
	for _, file := range []string{admin, password} {
		if err := os.WriteFile(file, []byte("test-only-secret-at-least16"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	state := filepath.Join(root, "state")
	if err := run([]string{"init", "--state", state, "--origin", "https://minerva:9443", "--alias", "https://192.0.2.10:9443", "--alias", "https://192.0.2.10:9444", "--admin-key-file", admin, "--password-file", password}); err != nil {
		t.Fatal(err)
	}
	c, err := app.Load(state)
	if err != nil || len(c.Aliases) != 2 {
		t.Fatal("repeatable aliases not saved", err)
	}
	if err = run([]string{"configure", "--state", state, "--auto", "--port", "9555"}); err != nil {
		t.Fatal(err)
	}
	c, err = app.Load(state)
	if err != nil || !strings.HasSuffix(c.Origin, ":9555") {
		t.Fatal("discovered port not saved", err)
	}
	if err = run([]string{"configure", "--state", state, "--origin", "https://explicit:9555", "--port", "9555"}); err == nil {
		t.Fatal("ambiguous explicit/automatic port accepted")
	}
	if err = run([]string{"configure", "--state", state, "--auto", "--origin", "https://explicit:9555"}); err == nil {
		t.Fatal("ambiguous explicit/automatic origin accepted")
	}
	if err = run([]string{"configure", "--state", state, "--alias", "https://192.0.2.11:9555", "--clear-aliases"}); err == nil {
		t.Fatal("conflicting alias options accepted")
	}
	if err = run([]string{"configure", "--state", state, "--clear-aliases"}); err != nil {
		t.Fatal(err)
	}
	c, err = app.Load(state)
	if err != nil || len(c.Aliases) != 0 {
		t.Fatal("alias removal not saved", err)
	}
	second := filepath.Join(root, "auto-state")
	if err = run([]string{"init", "--state", second, "--port", "9666", "--admin-key-file", admin, "--password-file", password}); err != nil {
		t.Fatal(err)
	}
	c, err = app.Load(second)
	if err != nil || !strings.HasSuffix(c.Origin, ":9666") {
		t.Fatal("automatic init failed", err)
	}
}

func TestCLIConfigureSeparateListenerPreservesOriginsAndIdentity(t *testing.T) {
	root := t.TempDir()
	admin, password := filepath.Join(root, "admin"), filepath.Join(root, "password")
	for _, file := range []string{admin, password} {
		if err := os.WriteFile(file, []byte("test-only-secret-at-least16"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	state := filepath.Join(root, "state")
	if err := run([]string{"init", "--state", state, "--origin", "https://gateway.example.test", "--alias", "https://127.0.0.1:8443", "--listen-port", "9443", "--admin-key-file", admin, "--password-file", password}); err != nil {
		t.Fatal(err)
	}
	before, err := app.Load(state)
	if err != nil {
		t.Fatal(err)
	}
	signing, err := os.ReadFile(filepath.Join(state, "signing-key"))
	if err != nil {
		t.Fatal(err)
	}
	if before.ListenPort != 9443 {
		t.Fatal("init did not save listen port")
	}
	for _, port := range []string{"9553", "0"} {
		if err := run([]string{"configure", "--state", state, "--listen-port", port}); err != nil {
			t.Fatal(err)
		}
		after, err := app.Load(state)
		if err != nil {
			t.Fatal(err)
		}
		if after.Origin != before.Origin || strings.Join(after.Aliases, ",") != strings.Join(before.Aliases, ",") || after.AdminKeyFile != before.AdminKeyFile {
			t.Fatal("listener update altered identity/origins")
		}
		actual, err := os.ReadFile(filepath.Join(state, "signing-key"))
		if err != nil || string(actual) != string(signing) {
			t.Fatal("listener update rotated signing key")
		}
	}
	if err := run([]string{"configure", "--state", state, "--listen-port", "65536"}); err == nil {
		t.Fatal("invalid port accepted")
	}
	after, err := app.Load(state)
	if err != nil || after.ListenPort != 0 {
		t.Fatal("failed change was saved")
	}
}
