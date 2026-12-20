package main

import (
	"context"
	"errors"
	"time"

	app "github.com/Streaming-Tech/lemongate/internal/runtime"
)

func initManaged(state string, c app.Config, authcrunch string) error {
	session, err := app.BeginSetup(state)
	if err != nil {
		return err
	}
	defer session.Close()
	if _, found := session.Existing(); found {
		return errors.New("managed file setup is for new installations; use interactive init to update existing credentials")
	}
	admin, err := app.ReadSecret(c.AdminKeyFile)
	if err != nil {
		return err
	}
	password, err := app.ReadSecret(c.PasswordFile)
	if err != nil {
		return err
	}
	if err = app.ValidateAdminSecret(admin); err != nil {
		return err
	}
	if err = app.ValidateBrowserPassword(password); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	hash, err := hashBrowserPassword(ctx, authcrunch, password)
	if err != nil {
		return err
	}
	return session.Commit(c, admin, password, hash)
}

// File-based updates let the installer retain its single terminal prompt flow.
// SetupSession owns locking, credential staging and preservation of existing users.
func configureCredentials(state, primary string, aliases []string, replaceAliases bool, listenPort *int, adminFile, passwordFile, authcrunch string) error {
	session, err := app.BeginSetup(state)
	if err != nil {
		return err
	}
	defer session.Close()
	c, found := session.Existing()
	if !found {
		return errors.New("initialise LemonGate before reconfiguring it")
	}
	if primary != "" {
		c.Origin = primary
	}
	if replaceAliases {
		c.Aliases = append([]string(nil), aliases...)
	}
	if listenPort != nil {
		c.ListenPort = *listenPort
	}
	if err := c.Validate(); err != nil {
		return err
	}
	var admin, password, hash string
	if adminFile != "" {
		admin, err = app.ReadSecret(adminFile)
		if err != nil {
			return err
		}
		if err := app.ValidateAdminSecret(admin); err != nil {
			return err
		}
	}
	if passwordFile != "" {
		password, err = app.ReadSecret(passwordFile)
		if err != nil {
			return err
		}
		if err := app.ValidateBrowserPassword(password); err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		hash, err = hashBrowserPassword(ctx, authcrunch, password)
		if err != nil {
			return err
		}
	}
	return session.Commit(c, admin, password, hash)
}
