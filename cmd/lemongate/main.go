package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	app "github.com/Streaming-Tech/lemongate/internal/runtime"
)

var version = "dev"

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "lemongate:", err)
		os.Exit(1)
	}
}
func run(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: lemongate init|configure|origins|run|export-ca|version")
	}
	if args[0] == "version" {
		fmt.Println(version)
		return nil
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	state := fs.String("state", "/state", "private state directory")
	switch args[0] {
	case "init":
		c := app.Config{}
		interactive := fs.Bool("interactive", false, "prompt for settings and credentials on a terminal")
		managed := fs.Bool("managed-secrets", false, "copy file credentials into managed state and hash the browser password (new installations only)")
		clearAliases := fs.Bool("clear-aliases", false, "clear saved aliases in interactive setup")
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		authcrunch := fs.String("authcrunch", filepath.Join(filepath.Dir(executable), "authcrunch"), "bundled AuthCrunch executable for password hashing")
		port := fs.Int("port", 8443, "public HTTPS port when --origin is omitted")
		fs.StringVar(&c.Origin, "origin", "", "primary public HTTPS origin")
		fs.IntVar(&c.ListenPort, "listen-port", 0, "internal HTTPS listen port (0 uses public origin ports)")
		fs.Var((*originsFlag)(&c.Aliases), "alias", "additional public HTTPS origin (repeatable)")
		fs.StringVar(&c.Upstream, "upstream", "http://127.0.0.1:13305", "loopback Lemonade origin")
		fs.StringVar(&c.AdminKeyFile, "admin-key-file", "", "Lemonade admin key file")
		fs.StringVar(&c.PasswordFile, "password-file", "", "initial local portal password file")
		fs.StringVar(&c.Username, "username", "admin", "initial local username")
		fs.StringVar(&c.TLS, "tls", "internal", "internal, acme or external")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		provided := make(map[string]bool)
		fs.Visit(func(f *flag.Flag) { provided[f.Name] = true })
		if provided["origin"] && provided["port"] {
			return errors.New("use --port with automatic discovery, or include the port in --origin")
		}
		if *clearAliases && len(c.Aliases) > 0 {
			return errors.New("use --alias or --clear-aliases, not both")
		}
		filesMissing := c.AdminKeyFile == "" && c.PasswordFile == ""
		terminal := isTerminal(os.Stdin)
		if *interactive || (filesMissing && terminal) {
			if *managed {
				return errors.New("--managed-secrets requires --admin-key-file and --password-file")
			}
			if !terminal {
				return errors.New("interactive setup requires a terminal; use podman run --rm -it")
			}
			if !filesMissing {
				return errors.New("interactive setup manages credentials in state; omit --admin-key-file and --password-file")
			}
			abs, err := filepath.Abs(*state)
			if err != nil {
				return err
			}
			ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT, syscall.SIGTSTP)
			defer stop()
			err = setupInteractive(ctx, abs, c, *port, provided, *clearAliases, *authcrunch, &terminalPrompter{input: os.Stdin, output: os.Stdout}, os.Stdout)
			if errors.Is(err, io.EOF) {
				return errors.New("setup input ended; configuration was not saved")
			}
			return err
		}
		if c.AdminKeyFile == "" || c.PasswordFile == "" {
			return errors.New("provide both --admin-key-file and --password-file for automation, or use podman run --rm -it for interactive setup")
		}
		if *clearAliases {
			return errors.New("--clear-aliases requires interactive setup or the configure command")
		}
		if c.Origin == "" {
			primary, aliases, err := app.DiscoverOrigins(*port)
			if err != nil {
				return err
			}
			c.Origin = primary
			c.Aliases = append(c.Aliases, aliases...)
		} else {
			suppliedPort := false
			fs.Visit(func(f *flag.Flag) {
				if f.Name == "port" {
					suppliedPort = true
				}
			})
			if suppliedPort {
				return errors.New("use --port with automatic discovery, or include the port in --origin")
			}
		}
		abs, err := filepath.Abs(*state)
		if err != nil {
			return err
		}
		if *managed {
			err = initManaged(abs, c, *authcrunch)
		} else {
			err = app.Init(abs, c)
		}
		if err != nil {
			return err
		}
		fmt.Println("Initialised LemonGate. Keep the state directory and secret files private.")
		fmt.Println("Browser login username:", c.Username)
		if c.ListenPort != 0 {
			fmt.Println("HTTPS listen port:", c.ListenPort)
		}
		for _, value := range c.Origins() {
			fmt.Println("HTTPS address:", value)
		}
		fmt.Println("Lemonade allowed_origins:", strings.Join(c.Origins(), ","))
		return nil
	case "configure":
		auto := fs.Bool("auto", false, "discover hostname and optional default-interface IPv4, replacing origins")
		port := fs.Int("port", 8443, "HTTPS port for --auto discovery")
		origin := fs.String("origin", "", "primary public HTTPS origin")
		listenPort := fs.Int("listen-port", 0, "internal HTTPS listen port (0 restores public origin ports)")
		var aliases originsFlag
		fs.Var(&aliases, "alias", "replacement additional HTTPS origin (repeatable)")
		clear := fs.Bool("clear-aliases", false, "remove all additional origins")
		adminFile := fs.String("admin-key-file", "", "replace the managed Lemonade admin key from a private file")
		passwordFile := fs.String("password-file", "", "replace the browser password from a private file")
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		authcrunch := fs.String("authcrunch", filepath.Join(filepath.Dir(executable), "authcrunch"), "bundled AuthCrunch executable for password hashing")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		var listener *int
		fs.Visit(func(f *flag.Flag) {
			if f.Name == "listen-port" {
				listener = listenPort
			}
		})
		if *auto {
			if *origin != "" || *clear || len(aliases) > 0 {
				return errors.New("use --auto or explicit origin/alias options, not both")
			}
			primary, discovered, err := app.DiscoverOrigins(*port)
			if err != nil {
				return err
			}
			*origin = primary
			aliases = discovered
			*clear = true
		} else {
			suppliedPort := false
			fs.Visit(func(f *flag.Flag) {
				if f.Name == "port" {
					suppliedPort = true
				}
			})
			if suppliedPort {
				return errors.New("--port requires --auto; otherwise include the port in --origin")
			}
		}
		if !*auto && *clear && len(aliases) != 0 {
			return errors.New("use --alias or --clear-aliases, not both")
		}
		if *origin == "" && len(aliases) == 0 && !*clear && listener == nil && *adminFile == "" && *passwordFile == "" {
			return errors.New("configure requires an origin, listener or credential option")
		}
		if *adminFile != "" || *passwordFile != "" {
			if err := configureCredentials(*state, *origin, []string(aliases), *clear || len(aliases) > 0, listener, *adminFile, *passwordFile, *authcrunch); err != nil {
				return err
			}
		} else if err := app.ConfigureOrigins(*state, *origin, []string(aliases), *clear || len(aliases) > 0, listener); err != nil {
			return err
		}
		fmt.Println("Updated LemonGate configuration. Restart LemonGate and update native Lemonade's allowed_origins to match.")
		updated, err := app.Load(*state)
		if err != nil {
			return fmt.Errorf("origins saved but readback failed: %w", err)
		}
		for _, value := range updated.Origins() {
			fmt.Println("HTTPS address:", value)
		}
		if updated.ListenPort != 0 {
			fmt.Println("HTTPS listen port:", updated.ListenPort)
		}
		fmt.Println("Lemonade allowed_origins:", strings.Join(updated.Origins(), ","))
		return nil
	case "origins":
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		c, err := app.Load(*state)
		if err != nil {
			return err
		}
		fmt.Println(strings.Join(c.Origins(), ","))
		return nil
	case "export-ca":
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		b, _, err := app.PublicCA(*state)
		if err != nil {
			return err
		}
		_, err = os.Stdout.Write(b)
		return err
	case "run":
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		dir := filepath.Dir(executable)
		auth := fs.String("authcrunch", filepath.Join(dir, "authcrunch"), "AuthCrunch executable")
		adapter := fs.String("adapter", filepath.Join(dir, "lemongate-adapter"), "adapter executable")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		return app.Run(ctx, *state, *auth, *adapter)
	default:
		return fmt.Errorf("unknown command %q", args[0])
	}
}

// originsFlag accepts repeated, explicit origins instead of parsing a comma-delimited authority.
type originsFlag []string

func (o *originsFlag) String() string         { return fmt.Sprint([]string(*o)) }
func (o *originsFlag) Set(value string) error { *o = append(*o, value); return nil }
