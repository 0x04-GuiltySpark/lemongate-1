package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/Streaming-Tech/lemongate/internal/origin"
	app "github.com/Streaming-Tech/lemongate/internal/runtime"
)

type setupPrompter interface {
	line(context.Context, string, bool) (string, error)
}

func withPort(value string, port int) (string, error) {
	u, err := url.Parse(value)
	if err != nil {
		return "", err
	}
	return origin.Normalize("https://" + net.JoinHostPort(u.Hostname(), strconv.Itoa(port)))
}
func mergeSetupConfig(c, requested app.Config, existing bool, port int, provided map[string]bool, clear bool) (app.Config, error) {
	c.Aliases = append([]string(nil), c.Aliases...)
	if !existing {
		c = requested
		c.Aliases = append([]string(nil), c.Aliases...)
		if c.Origin == "" {
			primary, aliases, err := app.DiscoverOrigins(port)
			if err != nil {
				return c, err
			}
			c.Origin = primary
			c.Aliases = append(c.Aliases, aliases...)
		}
		return c, nil
	}
	if provided["username"] && requested.Username != c.Username {
		return c, errors.New("setup cannot rename an existing browser user")
	}
	if provided["listen-port"] {
		c.ListenPort = requested.ListenPort
	}
	if provided["origin"] {
		c.Origin = requested.Origin
	}
	if provided["port"] {
		var err error
		c.Origin, err = withPort(c.Origin, port)
		if err != nil {
			return c, err
		}
		for i, value := range c.Aliases {
			c.Aliases[i], err = withPort(value, port)
			if err != nil {
				return c, err
			}
		}
	}
	if clear {
		c.Aliases = nil
	}
	if provided["alias"] {
		seen := map[string]bool{}
		for _, v := range c.Origins() {
			seen[v] = true
		}
		for _, v := range requested.Aliases {
			normal, err := origin.Normalize(v)
			if err != nil {
				return c, err
			}
			if !seen[normal] {
				c.Aliases = append(c.Aliases, normal)
				seen[normal] = true
			}
		}
	}
	if provided["upstream"] {
		c.Upstream = requested.Upstream
	}
	if provided["tls"] {
		c.TLS = requested.TLS
	}
	return c, nil
}

func promptDefault(ctx context.Context, p setupPrompter, label, current string) (string, error) {
	value, err := p.line(ctx, label+" ["+current+"]: ", false)
	if err != nil {
		return "", err
	}
	if value == "" {
		return current, nil
	}
	return strings.TrimSpace(value), nil
}
func setupInteractive(ctx context.Context, state string, requested app.Config, port int, provided map[string]bool, clear bool, authcrunch string, p setupPrompter, out io.Writer) error {
	session, err := app.BeginSetup(state)
	if err != nil {
		return err
	}
	defer session.Close()
	previous, exists := session.Existing()
	c, err := mergeSetupConfig(previous, requested, exists, port, provided, clear)
	if err != nil {
		return err
	}
	if exists {
		fmt.Fprintln(out, "Existing LemonGate configuration found. Press Enter to keep current values.")
	} else {
		fmt.Fprintln(out, "LemonGate setup. Credentials are stored privately in the state volume.")
	}
	for {
		c.Origin, err = promptDefault(ctx, p, "Public HTTPS origin", c.Origin)
		if err != nil {
			return err
		}
		aliases, err := promptDefault(ctx, p, "Additional HTTPS origins (comma-separated; '-' for none)", strings.Join(c.Aliases, ", "))
		if err != nil {
			return err
		}
		c.Aliases = nil
		if aliases != "" && aliases != "-" {
			for _, v := range strings.Split(aliases, ",") {
				c.Aliases = append(c.Aliases, strings.TrimSpace(v))
			}
		}
		c.Upstream, err = promptDefault(ctx, p, "Loopback Lemonade URL", c.Upstream)
		if err != nil {
			return err
		}
		check := c
		if check.AdminKeyFile == "" {
			check.AdminKeyFile = filepath.Join(state, "pending-admin")
		}
		if check.PasswordFile == "" && check.PasswordHash == "" {
			check.PasswordFile = filepath.Join(state, "pending-password")
		}
		if err = check.Validate(); err == nil {
			break
		}
		fmt.Fprintln(out, "Invalid configuration:", err, "Please enter the addresses again.")
	}
	oldAdmin, adminErr := "", error(nil)
	if exists {
		oldAdmin, adminErr = app.ReadSecret(previous.AdminKeyFile)
	}
	keepAdmin := exists && adminErr == nil && app.ValidateAdminSecret(oldAdmin) == nil
	adminLabel := "LEMONADE_ADMIN_API_KEY (use the same value in native Lemonade)"
	if keepAdmin {
		adminLabel += " (Enter to keep)"
	} else if exists {
		fmt.Fprintln(out, "Previous admin-key file is unavailable. Re-enter the native service's LEMONADE_ADMIN_API_KEY to migrate it into this state volume.")
	}
	var admin string
	for {
		admin, err = p.line(ctx, adminLabel+": ", true)
		if err != nil {
			return err
		}
		if admin == "" && keepAdmin {
			break
		}
		if err = app.ValidateAdminSecret(admin); err == nil {
			break
		}
		fmt.Fprintln(out, "LEMONADE_ADMIN_API_KEY must contain at least 16 non-whitespace characters on one line. Choose a strong key now and use the same value in native Lemonade; for an existing service, update its key too if you change it here.")
	}
	oldPassword, passwordErr := "", error(nil)
	if exists && previous.PasswordHash == "" {
		oldPassword, passwordErr = app.ReadSecret(previous.PasswordFile)
	}
	keepPassword := exists && (previous.PasswordHash != "" || (passwordErr == nil && app.ValidateBrowserPassword(oldPassword) == nil))
	passwordLabel := "Choose a new LemonGate browser password for " + c.Username
	if keepPassword {
		passwordLabel += " (Enter to keep)"
	} else if exists {
		fmt.Fprintln(out, "Previous browser credential is unavailable. Choose a new password for the existing browser user.")
	}
	var password, hash string
	for {
		password, err = p.line(ctx, passwordLabel+": ", true)
		if err != nil {
			return err
		}
		if password == "" && keepPassword {
			// A readable legacy plaintext file is migrated to a managed hash.
			if previous.PasswordHash == "" {
				password = oldPassword
			}
			break
		}
		if err = app.ValidateBrowserPassword(password); err != nil {
			fmt.Fprintln(out, "Browser password must contain 16 to 72 bytes on one line. Choose a separate password; do not reuse a Lemonade API key.")
			continue
		}
		confirm, err := p.line(ctx, "Confirm new browser password: ", true)
		if err != nil {
			return err
		}
		if password != confirm {
			fmt.Fprintln(out, "Passwords did not match. Please enter the new password again.")
			continue
		}
		break
	}
	if password != "" {
		hash, err = hashBrowserPassword(ctx, authcrunch, password)
		if err != nil {
			return err
		}
	}
	if c.ListenPort != 0 {
		fmt.Fprintf(out, "HTTPS listen port: %d\n", c.ListenPort)
	}
	fmt.Fprintln(out, "The following HTTPS addresses will be saved:")
	for _, v := range c.Origins() {
		fmt.Fprintln(out, " ", v)
	}
	confirm, err := p.line(ctx, "Save configuration? [y/N]: ", false)
	if err != nil {
		return err
	}
	if ctx.Err() != nil {
		return errSetupCancelled
	}
	if strings.ToLower(strings.TrimSpace(confirm)) != "y" && strings.ToLower(strings.TrimSpace(confirm)) != "yes" {
		return errSetupCancelled
	}
	if err = session.Commit(c, admin, password, hash); err != nil {
		return err
	}
	fmt.Fprintf(out, "Browser login username: %s\n", c.Username)
	fmt.Fprintf(out, "Lemonade allowed_origins: %s\n", strings.Join(c.Origins(), ","))
	fmt.Fprintln(out, "Saved LemonGate configuration. Existing users and CA are preserved. Restart LemonGate and match native Lemonade's allowed_origins to these addresses.")
	return nil
}
