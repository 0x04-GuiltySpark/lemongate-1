package runtime

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

// ConfigureOrigins changes public origins and their optional listener while preserving identity and PKI.
// The runtime lock prevents replacing configuration while a process still serves it.
func ConfigureOrigins(state, primary string, aliases []string, replaceAliases bool, listenPort *int) error {
	lock, err := os.OpenFile(filepath.Join(state, ".run.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return fmt.Errorf("open state lock: %w", err)
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.New("stop LemonGate before configuring origins")
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	c, err := Load(state)
	if err != nil {
		return err
	}
	if listenPort != nil {
		c.ListenPort = *listenPort
	}
	if primary != "" {
		c.Origin = primary
	}
	if replaceAliases {
		c.Aliases = append([]string(nil), aliases...)
	}
	if err = c.Validate(); err != nil {
		return err
	}
	data, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(state, ".config-*")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	defer f.Close()
	if _, err = f.Write(append(data, '\n')); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(name, filepath.Join(state, "config.json")); err != nil {
		return err
	}
	dir, err := os.Open(state)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}
