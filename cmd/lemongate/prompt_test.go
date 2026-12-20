package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	app "github.com/Streaming-Tech/lemongate/internal/runtime"
)

// The test executable acts as a first-party hash-helper fixture. Real bcrypt
// verification belongs to the AuthCrunch integration, not this wiring check.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "hash-password" {
		if strings.Join(os.Args[1:], " ") != "hash-password --algorithm bcrypt --bcrypt-cost 14" || len(os.Environ()) != 0 {
			os.Exit(2)
		}
		input, _ := io.ReadAll(os.Stdin)
		if !bytes.HasSuffix(input, []byte("\n")) || bytes.Count(input, []byte("\n")) != 1 {
			os.Exit(3)
		}
		if string(input) == "malformed-hash-fixture\n" {
			fmt.Println("not-a-hash")
			os.Exit(0)
		}
		fmt.Println("$2a$14$" + strings.Repeat("A", 53))
		os.Exit(0)
	}
	os.Exit(m.Run())
}

type scriptedSetup struct {
	answers  []string
	calls    int
	secrets  []bool
	onPrompt func(string)
}

func (p *scriptedSetup) line(_ context.Context, prompt string, secret bool) (string, error) {
	if p.onPrompt != nil {
		p.onPrompt(prompt)
	}
	p.secrets = append(p.secrets, secret)
	if p.calls == len(p.answers) {
		return "", io.EOF
	}
	answer := p.answers[p.calls]
	p.calls++
	return answer, nil
}
func initialSetupConfig() app.Config {
	return app.Config{Origin: "https://minerva:9443", Aliases: []string{"https://192.0.2.10:9443"}, Upstream: "http://127.0.0.1:13305", Username: "admin", TLS: "internal"}
}

func TestInteractiveSetupRepromptsAndKeepsManagedCredentials(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	const admin = "native-admin-fixture-0123456789"
	const password = "separate-browser-fixture-password"
	p := &scriptedSetup{answers: []string{"", "", "", "short", admin, password, "mismatch", password, password, "y"}}
	var output bytes.Buffer
	if err := setupInteractive(context.Background(), state, initialSetupConfig(), 9443, nil, false, os.Args[0], p, &output); err != nil {
		t.Fatal(err)
	}
	if p.calls != 10 {
		t.Fatalf("unexpected prompt count %d", p.calls)
	}
	for i, secret := range p.secrets {
		want := i >= 3 && i < 9
		if secret != want {
			t.Fatalf("secret flag at prompt %d is %v", i, secret)
		}
	}
	if !strings.Contains(output.String(), "same value in native Lemonade") || !strings.Contains(output.String(), "did not match") {
		t.Fatal("missing actionable validation")
	}
	if strings.Contains(output.String(), admin) || strings.Contains(output.String(), password) || strings.Contains(output.String(), "$2a$") {
		t.Fatal("credential leaked into prompt output")
	}
	config, err := app.Load(state)
	if err != nil {
		t.Fatal(err)
	}
	if config.PasswordHash == "" || config.PasswordFile != "" {
		t.Fatal("browser password not migrated to hash-only config")
	}
	key, err := app.ReadSecret(config.AdminKeyFile)
	if err != nil || key != admin {
		t.Fatal("native admin key not stored", err)
	}
	before, err := os.ReadFile(filepath.Join(state, "signing-key"))
	if err != nil {
		t.Fatal(err)
	}
	keep := &scriptedSetup{answers: []string{"", "", "", "", "", "y"}}
	requested := initialSetupConfig()
	requested.Origin = "https://new-name:9443"
	if err = setupInteractive(context.Background(), state, requested, 9443, map[string]bool{"origin": true}, false, "nonexistent-hash-helper", keep, &output); err != nil {
		t.Fatal(err)
	}
	after, err := app.Load(state)
	if err != nil {
		t.Fatal(err)
	}
	if after.Origin != requested.Origin || after.PasswordHash != config.PasswordHash || after.AdminKeyFile != config.AdminKeyFile {
		t.Fatal("rerun changed kept credential or missed explicit origin")
	}
	signing, _ := os.ReadFile(filepath.Join(state, "signing-key"))
	if !bytes.Equal(before, signing) {
		t.Fatal("rerun replaced identity")
	}
}

func TestInteractiveCancellationDoesNotCommit(t *testing.T) {
	for _, failure := range []string{"eof", "decline", "cancel"} {
		t.Run(failure, func(t *testing.T) {
			state := filepath.Join(t.TempDir(), "state")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			answers := []string{"", "", "", "native-admin-fixture-0123456789", "separate-browser-fixture-password", "separate-browser-fixture-password", "n"}
			if failure == "eof" {
				answers = answers[:3]
			}
			if failure == "cancel" {
				answers[len(answers)-1] = "y"
			}
			p := &scriptedSetup{answers: answers, onPrompt: func(prompt string) {
				if failure == "cancel" && strings.HasPrefix(prompt, "Save configuration?") {
					cancel()
				}
			}}
			if err := setupInteractive(ctx, state, initialSetupConfig(), 9443, nil, false, os.Args[0], p, io.Discard); err == nil {
				t.Fatal("cancelled setup succeeded")
			}
			for _, name := range []string{"config.json", "signing-key", "users.json"} {
				if _, err := os.Stat(filepath.Join(state, name)); !os.IsNotExist(err) {
					t.Fatal("cancelled setup created identity", name, err)
				}
			}
		})
	}
}
func TestHashHelperValidationAndCancellation(t *testing.T) {
	if _, err := hashBrowserPassword(context.Background(), os.Args[0], "malformed-hash-fixture"); err == nil {
		t.Fatal("accepted malformed hash")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := hashBrowserPassword(ctx, os.Args[0], "sensitive-cancelled-password"); err == nil || strings.Contains(err.Error(), "sensitive") {
		t.Fatal("cancelled helper succeeded or leaked password", err)
	}
}
func TestInteractiveRequiresTerminal(t *testing.T) {
	file, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if isTerminal(file) {
		t.Fatal("accepted non-terminal")
	}
	_, err = (&terminalPrompter{input: file, output: io.Discard}).line(context.Background(), "Secret: ", true)
	if err == nil || !strings.Contains(err.Error(), "-it") {
		t.Fatal("missing terminal guidance", err)
	}
}
func TestSetupPortAndAliasFlagsPreserveDefaults(t *testing.T) {
	existing := initialSetupConfig()
	requested := initialSetupConfig()
	requested.Aliases = []string{"https://minerva.local:9555"}
	got, err := mergeSetupConfig(existing, requested, true, 9555, map[string]bool{"port": true, "alias": true}, false)
	if err != nil {
		t.Fatal(err)
	}
	if got.Origin != "https://minerva:9555" || len(got.Aliases) != 2 || got.Aliases[0] != "https://192.0.2.10:9555" {
		t.Fatal("rerun discarded existing addresses", got)
	}
	if _, err = mergeSetupConfig(existing, app.Config{Username: "other"}, true, 9443, map[string]bool{"username": true}, false); err == nil {
		t.Fatal("renamed existing browser account")
	}
}

func TestInteractiveSetupRetainsExplicitListenPort(t *testing.T) {
	existing := initialSetupConfig()
	existing.ListenPort = 8443
	merged, err := mergeSetupConfig(existing, app.Config{ListenPort: 9443}, true, 8443, map[string]bool{"listen-port": true}, false)
	if err != nil || merged.ListenPort != 9443 || merged.Origin != existing.Origin {
		t.Fatalf("listener option lost: %+v %v", merged, err)
	}
	merged, err = mergeSetupConfig(merged, app.Config{}, true, 8443, map[string]bool{}, false)
	if err != nil || merged.ListenPort != 9443 {
		t.Fatal("ordinary reconfiguration cleared the listener", err)
	}
}
