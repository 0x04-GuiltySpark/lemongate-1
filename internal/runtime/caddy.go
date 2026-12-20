package runtime

import (
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

func q(s string) string { return strconv.Quote(s) }

// Caddyfile only contains validated origins and quoted configuration values.
// The machine branch is deliberately first, so a supplied bad key cannot fall
// back to the privilege of an existing browser cookie.
func Caddyfile(state string, c Config, signing string) (string, error) {
	if err := c.Validate(); err != nil {
		return "", err
	}
	if len(signing) != 64 || strings.ContainsAny(signing, "{}\r\n\"") {
		return "", fmt.Errorf("invalid signing key")
	}
	socket, _ := Paths(state)
	staticUser, err := configuredBrowserUser(state, c)
	if err != nil {
		return "", err
	}
	var federation, enabled, transforms string
	if f := c.Federation; f != nil {
		federation = fmt.Sprintf("oauth identity provider external {\n driver %s\n realm external\n client_id %s\n client_secret {env.LEMONGATE_OAUTH_SECRET}\n base_auth_url %s\n", "generic", q(f.ClientID), q(strings.TrimSuffix(f.Issuer, "/")))
		if f.Driver == "generic" || f.Driver == "gitlab" {
			federation += " metadata_url " + q(strings.TrimSuffix(f.Issuer, "/")+"/.well-known/openid-configuration") + "\n scopes openid email profile\n"
		}
		federation += "}\n"
		enabled = "enable identity provider external\n"
		// Only local identities retain their native administrative roles. An
		// upstream role named authp/admin must not bypass subject admission.
		transforms = "transform user {\n no exact match origin local\n action delete roles\n}\n"
		for _, subject := range f.AllowedSubjects {
			transforms += "transform user {\n match origin external\n match sub " + q(subject) + "\n action add role authp/user\n action add role lemongate/admin\n}\n"
		}
	}
	template := `{
 admin off
 persist_config off
 auto_https disable_redirects
 skip_install_trust
 servers {
  max_header_size 8KB
 }
 security {
  state {
   directory %s
  }
  local identity store localdb {
   realm local
   path %s
   %s
  }
  %s
  authentication portal lemongate {
   crypto default token lifetime 43200
   crypto key sign-verify %s
   enable identity store localdb
   %s
   cookie path /
   cookie lifetime 43200
   cookie same site lax
   cookie insecure disabled
   cookie guess domain disabled
   ui {
    meta title "LemonGate"
    meta description "Sign in to manage Lemonade securely."
    logo url /assets/images/lemongate.png
    logo description "LemonGate"
    static_asset assets/images/lemongate.png image/png %s
    custom css path %s
    custom js path %s
    template login %s
    template sandbox %s
   }
   %s
  }
  %s
 }
}
`
	errorHandler := ` handle_errors {
  header Content-Type application/json
  respond "{\"error\":\"request denied\"}" {err.status_code}
 }
`
	siteTemplate := `%s
 route {
  @wrong_authority expression !{http.request.hostport}.matches(%s)
  respond @wrong_authority "Unknown authority" 421
  request_header -X-Lemongate-Mode
  request_header -X-Lemongate-Origin
  request_header X-Lemongate-Origin %s
  @foreign_origin {
   header Origin *
   not header Origin %s
  }
  respond @foreign_origin "Origin not allowed" 403
  request_header -X-Forwarded-User
  request_header -X-Auth-User
  request_header -Forwarded
  request_header -X-Forwarded-Host
  request_header -X-Forwarded-Proto
  request_header -X-Forwarded-Port
  request_header -X-Forwarded-For
  @ping path /ping /ping/
  handle @ping {
   route {
    @ping_read method GET HEAD
    handle @ping_read {
     header Content-Type application/json
     header Cache-Control no-store
     respond "{\"status\":\"ok\"}" 200
    }
    handle {
     header Allow "GET, HEAD"
     respond "Method not allowed" 405
    }
   }
  }
  handle /_lemongate/ca.crt {
   request_header X-Lemongate-Mode certificate
   reverse_proxy %s
  }
  @machine header Authorization *
  handle @machine {
   request_header X-Lemongate-Mode api
   reverse_proxy %s
  }
  handle /auth/* {
   route {
   @applications {
    path /auth/portal /auth/portal/
    method GET HEAD
   }
   redir @applications / 303
   @unused_portal_path not path /auth/ /auth/login /auth/logout /auth/portal /auth/whoami /auth/sandbox/* /auth/assets/* /auth/oauth2/* /auth/provider/* /auth/favicon*
   respond @unused_portal_path "Portal application not enabled" 403
   @unsupported_auth_type {
    method POST PUT PATCH
    not header_regexp Content-Type "(?i)^(application/json|application/x-www-form-urlencoded)(; *charset=[A-Za-z0-9_-]+)?$"
   }
   header @unsupported_auth_type Content-Type application/json
   respond @unsupported_auth_type "{\"error\":\"unsupported authentication content type\"}" 415
   request_body {
    max_size 65536
   }
   authenticate with lemongate at /auth
   }
  }
  @api {
   path /v1/* /v0/* /api/* /internal/* /mcp /mcp/* /logs/* /spans/* /metrics
  }
  handle @api {
   @no_cookie not header Cookie *
   handle @no_cookie {
    request_header X-Lemongate-Mode api
    reverse_proxy %s
   }
   handle {
    request_header Accept application/json
    authorize with %s
    request_header X-Lemongate-Mode browser
    reverse_proxy %s
   }
  }
  handle {
   authorize with %s
   request_header X-Lemongate-Mode browser
   reverse_proxy %s
  }
 }
%s
`
	var policies, sites, proxied strings.Builder
	var addresses []string
	seenAddresses := make(map[string]bool)
	upstream := "unix/" + socket
	// Sites sharing a port share the same listeners. A wildcard listener is
	// needed only when at least one explicitly configured origin is non-local.
	bindings := make(map[string]map[string]bool)
	for _, value := range c.Origins() {
		u, _ := url.Parse(value)
		port := u.Port()
		if c.ListenPort != 0 {
			port = strconv.Itoa(c.ListenPort)
		}
		if port == "" {
			port = "443"
		}
		if bindings[port] == nil {
			bindings[port] = make(map[string]bool)
		}
		host := u.Hostname()
		if host == "localhost" {
			host = "127.0.0.1"
		}
		if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
			host = ""
		}
		bindings[port][host] = true
	}
	bindFor := func(port string) string {
		if port == "" {
			port = "443"
		}
		if bindings[port][""] {
			return ""
		}
		var hosts []string
		for host := range bindings[port] {
			hosts = append(hosts, host)
		}
		sort.Strings(hosts)
		return "\n bind " + strings.Join(hosts, " ")
	}
	for i, value := range c.Origins() {
		u, _ := url.Parse(value)
		browser, api := fmt.Sprintf("browser_%d", i), fmt.Sprintf("browser_api_%d", i)
		fmt.Fprintf(&policies, `authorization policy %s {
   set auth url %s
   set token sources cookie
   crypto key verify %s
   allow roles authp/admin lemongate/admin
  }
  authorization policy %s {
   set token sources cookie
   crypto key verify %s
   allow roles authp/admin lemongate/admin
   disable auth redirect
  }
`, browser, q(value+"/auth/"), q(signing), api, q(signing))
		tls := "tls internal"
		address := value
		if c.TLS == "acme" {
			tls = ""
		}
		if c.TLS == "external" {
			address = "http://" + net.JoinHostPort(u.Hostname(), "8080")
			tls = "bind 127.0.0.1"
		} else {
			tls += bindFor(u.Port())
		}
		authority := regexp.QuoteMeta(u.Host)
		if u.Port() == "" {
			authority += "(:443)?"
		}
		authority = "(?i)^" + authority + "$"
		prefix := fmt.Sprintf("%s {\n %s\n%s", address, tls, errorHandler)
		routes := siteTemplate
		target := &sites
		if c.ListenPort != 0 {
			// HTTP authority selects the public origin; the TLS listener stays on
			// the configured backend port, including when public ports differ.
			address = "https://" + net.JoinHostPort(u.Hostname(), strconv.Itoa(c.ListenPort))
			if !seenAddresses[address] {
				addresses = append(addresses, address)
				seenAddresses[address] = true
			}
			prefix = fmt.Sprintf("@public_%d expression {http.request.hostport}.matches(%s)\n handle @public_%d {", i, q(authority), i)
			// Caddy matcher names are scoped to their site block.
			routes = strings.ReplaceAll(routes, "@", fmt.Sprintf("@origin_%d_", i))
			target = &proxied
		}
		fmt.Fprintf(target, routes, prefix, q(authority), q(value), q(value), q(upstream), q(upstream), q(upstream), api, q(upstream), browser, q(upstream), "}")
	}
	if c.ListenPort != 0 {
		fmt.Fprintf(&sites, "%s {\n tls internal%s\n%s route {\n%s respond \"Unknown authority\" 421\n }\n}\n", strings.Join(addresses, ", "), bindFor(strconv.Itoa(c.ListenPort)), errorHandler, proxied.String())
	}
	if c.TLS == "internal" {
		var ports []string
		for port := range bindings {
			ports = append(ports, port)
		}
		sort.Strings(ports)
		for _, port := range ports {
			// A configured certificate may complete TLS for an unrelated HTTP
			// Host. Reject that request explicitly instead of Caddy's empty 200.
			fmt.Fprintf(&sites, "https://:%s {\n tls internal%s\n respond \"Unknown host\" 421\n}\n", port, bindFor(port))
		}
	}
	global := fmt.Sprintf(template, q(filepath.Join(state, "auth-runtime")), q(filepath.Join(state, "users.json")), staticUser, federation, q(signing), enabled,
		q(filepath.Join(state, "ui", "lemongate.png")), q(filepath.Join(state, "ui", "lemongate.css")),
		q(filepath.Join(state, "ui", "lemongate.js")),
		q(filepath.Join(state, "ui", "login.template")), q(filepath.Join(state, "ui", "sandbox.template")),
		transforms, policies.String())
	return global + sites.String(), nil
}

// configuredBrowserUser lets AuthCrunch own user creation/password replacement.
// Unchanged active hashes omit overwrite, preserving credential revisions on restart.
func configuredBrowserUser(state string, c Config) (string, error) {
	if c.PasswordHash == "" {
		return "", nil
	}
	email := c.Username + "@lemongate.local"
	overwrite := ""
	var db struct {
		Users []struct {
			Username string `json:"username"`
			Email    struct {
				Address string `json:"address"`
			} `json:"email_address"`
			Passwords []struct {
				Hash     string `json:"hash"`
				Purpose  string `json:"purpose"`
				Disabled bool   `json:"disabled"`
				Expired  bool   `json:"expired"`
			} `json:"passwords"`
		} `json:"users"`
	}
	data, err := os.ReadFile(filepath.Join(state, "users.json"))
	if err != nil && !os.IsNotExist(err) {
		return "", fmt.Errorf("read local identity database: %w", err)
	}
	if err == nil {
		if json.Unmarshal(data, &db) != nil {
			return "", fmt.Errorf("local identity database is malformed")
		}
		rawHash := strings.SplitN(c.PasswordHash, ":", 3)[2]
		for _, user := range db.Users {
			if user.Username != c.Username {
				continue
			}
			if user.Email.Address != "" {
				email = user.Email.Address
			}
			overwrite = " overwrite"
			for _, password := range user.Passwords {
				if !password.Disabled && !password.Expired && (password.Purpose == "" || password.Purpose == "generic") && password.Hash == rawHash {
					overwrite = ""
					break
				}
			}
			break
		}
	}
	if strings.ContainsAny(email, "{}\r\n") {
		return "", fmt.Errorf("local administrator email contains unsupported configuration characters")
	}
	return fmt.Sprintf("user %s {\n email %s\n roles authp/admin\n password %s%s\n}\n", q(c.Username), q(email), q(c.PasswordHash), overwrite), nil
}
