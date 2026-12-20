package runtime

import (
	"bytes"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func TestConfigureOriginsPreservesIdentityAndRejectsRunningState(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	if err := Init(state, testConfig(t)); err != nil {
		t.Fatal(err)
	}
	identity, err := os.ReadFile(filepath.Join(state, "signing-key"))
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range []string{"users.json", "ca-fixture"} {
		if err = os.WriteFile(filepath.Join(state, file), []byte("retained identity fixture"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err = ConfigureOrigins(state, "https://minerva:9443", []string{"https://192.0.2.10:9443"}, true, nil); err != nil {
		t.Fatal(err)
	}
	c, err := Load(state)
	if err != nil || c.Origin != "https://minerva:9443" || len(c.Aliases) != 1 {
		t.Fatalf("configuration not applied: %+v, %v", c, err)
	}
	after, _ := os.ReadFile(filepath.Join(state, "signing-key"))
	if !bytes.Equal(identity, after) {
		t.Fatal("identity changed")
	}
	for _, file := range []string{"users.json", "ca-fixture"} {
		after, err := os.ReadFile(filepath.Join(state, file))
		if err != nil || string(after) != "retained identity fixture" {
			t.Fatal("identity state replaced", file, err)
		}
	}
	before, _ := os.ReadFile(filepath.Join(state, "config.json"))
	if err = ConfigureOrigins(state, "http://unsafe.example", nil, false, nil); err == nil {
		t.Fatal("invalid origin accepted")
	}
	after, _ = os.ReadFile(filepath.Join(state, "config.json"))
	if !bytes.Equal(before, after) {
		t.Fatal("failed validation changed configuration")
	}
	info, _ := os.Stat(filepath.Join(state, "config.json"))
	if info.Mode().Perm() != 0600 {
		t.Fatal("configuration permissions widened")
	}
	lock, err := os.OpenFile(filepath.Join(state, ".run.lock"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	if err = ConfigureOrigins(state, "https://other:9443", nil, false, nil); err == nil {
		t.Fatal("changed running configuration")
	}
	after, _ = os.ReadFile(filepath.Join(state, "config.json"))
	if !bytes.Equal(before, after) {
		t.Fatal("locked configuration changed")
	}
}

func TestConfigureOriginsRetainsOrClearsAliases(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state")
	c := testConfig(t)
	c.Aliases = []string{"https://192.0.2.10:9443"}
	if err := Init(state, c); err != nil {
		t.Fatal(err)
	}
	if err := ConfigureOrigins(state, "https://minerva:9443", nil, false, nil); err != nil {
		t.Fatal(err)
	}
	got, err := Load(state)
	if err != nil || len(got.Aliases) != 1 {
		t.Fatal("omitting aliases removed them", err)
	}
	if err := ConfigureOrigins(state, "", nil, true, nil); err != nil {
		t.Fatal(err)
	}
	got, err = Load(state)
	if err != nil || len(got.Aliases) != 0 {
		t.Fatal("explicit alias removal failed", err)
	}
}
