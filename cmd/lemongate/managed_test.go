package main

import (
	"context"
	app "github.com/Streaming-Tech/lemongate/internal/runtime"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestManagedFileSetupRetainsOnlyHashAndManagedAdmin(t *testing.T) {
	root := t.TempDir()
	admin := filepath.Join(root, "admin")
	password := filepath.Join(root, "password")
	for file, value := range map[string]string{admin: "admin-credential-fixture-12345", password: "browser-password-fixture-12345"} {
		if err := os.WriteFile(file, []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	state := filepath.Join(root, "state")
	args := []string{"init", "--managed-secrets", "--state", state, "--origin", "https://gateway.test:8443", "--admin-key-file", admin, "--password-file", password, "--authcrunch", os.Args[0]}
	if err := run(args); err != nil {
		t.Fatal(err)
	}
	c, err := app.Load(state)
	if err != nil {
		t.Fatal(err)
	}
	if c.PasswordFile != "" || !strings.HasPrefix(c.PasswordHash, "bcrypt:14:") || !strings.HasPrefix(c.AdminKeyFile, state+string(os.PathSeparator)) {
		t.Fatal("credentials not managed")
	}
	if err := os.Remove(admin); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(password); err != nil {
		t.Fatal(err)
	}
	if value, err := app.ReadSecret(c.AdminKeyFile); err != nil || value != "admin-credential-fixture-12345" {
		t.Fatal("managed admin unavailable", err)
	}
	before, err := os.ReadFile(filepath.Join(state, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := run(args); err == nil {
		t.Fatal("managed file setup overwrote existing state")
	}
	after, err := os.ReadFile(filepath.Join(state, "config.json"))
	if err != nil || string(before) != string(after) {
		t.Fatal("existing state changed", err)
	}
	if strings.Contains(string(before), "browser-password-fixture-12345") {
		t.Fatal("plaintext browser password persisted")
	}
}

func TestConfigureFilesPreservesKeptIdentityAndUpdatesCredentials(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	var output strings.Builder
	p := &scriptedSetup{answers: []string{"", "", "", "initial-admin-fixture-12345", "initial-browser-fixture-password", "initial-browser-fixture-password", "y"}}
	if err := setupInteractive(context.Background(), state, initialSetupConfig(), 9443, nil, false, os.Args[0], p, &output); err != nil {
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
	adminFile := filepath.Join(t.TempDir(), "admin")
	if err := os.WriteFile(adminFile, []byte("replacement-admin-fixture-12345"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{"configure", "--state", state, "--origin", "https://public.test", "--listen-port", "9443", "--clear-aliases", "--admin-key-file", adminFile}); err != nil {
		t.Fatal(err)
	}
	after, err := app.Load(state)
	if err != nil {
		t.Fatal(err)
	}
	if after.Origin != "https://public.test" || len(after.Aliases) != 0 || after.ListenPort != 9443 || after.PasswordHash != before.PasswordHash || after.Username != before.Username {
		t.Fatal("address update lost kept identity or password")
	}
	if key, err := app.ReadSecret(after.AdminKeyFile); err != nil || key != "replacement-admin-fixture-12345" {
		t.Fatal("administrator key not updated", err)
	}
	passwordFile := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(passwordFile, []byte("replacement-browser-fixture-password"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{"configure", "--state", state, "--password-file", passwordFile, "--authcrunch", os.Args[0]}); err != nil {
		t.Fatal(err)
	}
	updated, err := app.Load(state)
	if err != nil || updated.AdminKeyFile != after.AdminKeyFile || updated.Origin != after.Origin || updated.PasswordFile != "" || !strings.HasPrefix(updated.PasswordHash, "bcrypt:14:") {
		t.Fatal("password update lost kept settings or managed credentials", err)
	}
	if current, err := os.ReadFile(filepath.Join(state, "signing-key")); err != nil || string(current) != string(signing) {
		t.Fatal("signing identity changed", err)
	}
	// A hashing failure must not commit the simultaneous address/key changes.
	config, _ := os.ReadFile(filepath.Join(state, "config.json"))
	if err := run([]string{"configure", "--state", state, "--origin", "https://wrong.test", "--admin-key-file", adminFile, "--password-file", passwordFile, "--authcrunch", "missing-hash-helper"}); err == nil {
		t.Fatal("failed credential hashing was accepted")
	}
	if current, err := os.ReadFile(filepath.Join(state, "config.json")); err != nil || string(current) != string(config) {
		t.Fatal("failed update changed configuration", err)
	}
}
