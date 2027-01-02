// Command tally runs a Tally server and reads one from the command line.
//
// Results go to stdout; logs and errors go to stderr. The exit code is 0 on
// success and 1 on any failure.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"syscall"
	"time"

	"github.com/urfave/cli/v3"

	"github.com/MaxAnderson95/tally/api"
	"github.com/MaxAnderson95/tally/internal/access"
	"github.com/MaxAnderson95/tally/internal/config"
	"github.com/MaxAnderson95/tally/internal/fleet"
	"github.com/MaxAnderson95/tally/internal/httpapi"
	"github.com/MaxAnderson95/tally/internal/store"
	"github.com/MaxAnderson95/tally/web"
)

var version = "dev"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := command().Run(ctx, os.Args); err != nil {
		fmt.Fprintln(os.Stderr, "tally:", err)
		os.Exit(1)
	}
}

func command() *cli.Command {
	jsonFlag := &cli.BoolFlag{Name: "json", Usage: "print the API's State as JSON"}
	return &cli.Command{
		Name:        "tally",
		Usage:       "see what is left of your AI subscriptions",
		Version:     version,
		Description: "Every command except serve and service talks to the server at TALLY_URL, or the one on this machine.",
		Commands: []*cli.Command{
			{
				Name:  "serve",
				Usage: "run the server in the foreground",
				Description: "Example: TALLY_LISTEN=127.0.0.1:7484 tally serve\n\n" +
					"Settings: TALLY_LISTEN, TALLY_LOG_FILE, TALLY_NAME, TALLY_OPENCODE_DB, TALLY_OPENCODE_SERVICE, TALLY_STATE_DIR, TALLY_T3_DIR, TALLY_TOKEN.\n" +
					"Without TALLY_TOKEN the server creates a token in its state directory.",
				Action: func(ctx context.Context, _ *cli.Command) error { return serve(ctx) },
			},
			{
				Name:        "status",
				Usage:       "show accounts and remaining usage",
				Description: "Example: tally status --json | jq '.subscriptions[].name'",
				Flags:       []cli.Flag{jsonFlag},
				Action: func(ctx context.Context, cmd *cli.Command) error {
					return show(ctx, cmd, http.MethodGet, "/api/v2/state", nil)
				},
			},
			{
				Name:        "refresh",
				Usage:       "read usage from the providers now, then show it",
				Description: "Example: tally refresh",
				Flags:       []cli.Flag{jsonFlag},
				Action: func(ctx context.Context, cmd *cli.Command) error {
					return show(ctx, cmd, http.MethodPost, "/api/v2/refresh", nil)
				},
			},
			{
				Name:        "switch",
				Usage:       "make an account the active one on a machine",
				ArgsUsage:   "ACCOUNT",
				Description: "ACCOUNT is a name or login ID. A change puts enabled failover to sleep for two hours. Example: tally switch --provider anthropic Personal",
				Flags: []cli.Flag{jsonFlag,
					&cli.StringFlag{Name: "provider", Usage: "needed when several providers have an account of that name"},
					&cli.StringFlag{Name: "machine", Usage: "machine name or ID (default: the server's own)"}},
				Action: switchAccount,
			},
			{
				Name:        "wake",
				Usage:       "wake sleeping failover for a provider",
				ArgsUsage:   "PROVIDER",
				Description: "Example: tally wake --machine Laptop anthropic",
				Flags:       []cli.Flag{jsonFlag, &cli.StringFlag{Name: "machine", Usage: "machine name or ID (default: the server's own)"}},
				Action:      wakeFailover,
			},
			{
				Name:        "pair",
				Usage:       "create a code that lets a browser, app or other server connect",
				Description: "The code works once, for ten minutes. Example: tally pair --read-only",
				Flags:       []cli.Flag{&cli.BoolFlag{Name: "read-only", Usage: "allow reading only"}, &cli.BoolFlag{Name: "json", Usage: "print JSON"}},
				Action:      pair,
			},
			{
				Name:        "link",
				Usage:       "link this server to another one",
				ArgsUsage:   "URL CODE",
				Description: "Run `tally pair` on the other machine for the code. Example: tally link https://tally.example.com ABCD-2345",
				Flags:       []cli.Flag{jsonFlag},
				Action: func(ctx context.Context, cmd *cli.Command) error {
					if cmd.Args().Len() != 2 {
						return errors.New("link needs the other server's URL and a code from `tally pair`")
					}
					return show(ctx, cmd, http.MethodPost, "/api/v2/links", api.LinkRequest{URL: cmd.Args().Get(0), Code: cmd.Args().Get(1)})
				},
			},
			{
				Name:        "unlink",
				Usage:       "remove the link to a machine",
				ArgsUsage:   "MACHINE",
				Description: "MACHINE is a name or ID. Example: tally unlink devbox",
				Flags:       []cli.Flag{jsonFlag},
				Action:      unlink,
			},
			serviceCommand(),
		},
	}
}

func serve(ctx context.Context) error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	if cfg.LogFile != "" {
		if err := logTo(cfg.LogFile); err != nil {
			return err
		}
	}
	// Listen and lock first, so a second server exits before it touches saved state.
	listener, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	lock, err := store.Lock(cfg.StateDir)
	if err != nil {
		return err
	}
	defer lock.Close()
	token, err := cfg.Token(true)
	if err != nil {
		return err
	}
	machineID, err := cfg.MachineID()
	if err != nil {
		return err
	}
	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	clients, err := access.Open(filepath.Join(cfg.StateDir, "clients.json"), token, time.Now)
	if err != nil {
		return err
	}
	machine := api.Machine{ID: machineID, Name: cfg.Name, Icon: config.MachineIcon(), OS: runtime.GOOS, Version: version}
	machines, err := fleet.New(ctx, fleet.Config{
		Machine: machine, StateDir: cfg.StateDir, Database: cfg.Database, Service: cfg.Service, T3: cfg.T3,
		HTTP: &http.Client{Timeout: 10 * time.Second}, Access: clients, Log: log, Now: time.Now,
	})
	if err != nil {
		return err
	}
	server := &http.Server{
		Handler:           httpapi.New(machines, clients, machine, web.Files()),
		ReadHeaderTimeout: 10 * time.Second,
		// Ends open event streams and links when the server is asked to stop.
		BaseContext: func(net.Listener) context.Context { return ctx },
	}
	collected := make(chan struct{})
	go func() {
		defer close(collected)
		machines.Run()
	}()
	failed := make(chan error, 1)
	go func() { failed <- server.Serve(listener) }()
	log.Info("serving", "address", listener.Addr().String(), "version", version, "database", cfg.Database)

	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	timeout, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err = server.Shutdown(timeout)
	<-collected
	if errors.Is(err, context.DeadlineExceeded) {
		return server.Close()
	}
	return err
}

const maxLog = 1 << 20

// logTo sends everything this process would write to stderr, crashes included,
// to a file. launchd discards stderr, and its property list cannot name a file
// in the user's home. One older file is kept, so a server that launchd restarts
// again and again cannot fill the disk.
func logTo(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	if info, err := os.Stat(path); err == nil && info.Size() > maxLog {
		if err := os.Rename(path, path+".old"); err != nil {
			return err
		}
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	os.Stderr = file
	return debug.SetCrashOutput(file, debug.CrashOptions{})
}
