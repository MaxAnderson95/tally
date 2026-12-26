package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/urfave/cli/v3"

	"github.com/MaxAnderson95/tally/internal/store"
)

const unitName = "tally.service"

func serviceCommand() *cli.Command {
	linux := func(run func(context.Context, *cli.Command) error) cli.ActionFunc {
		return func(ctx context.Context, cmd *cli.Command) error {
			if runtime.GOOS != "linux" {
				return errors.New("this command is for Linux; on a Mac, the Tally app runs the server")
			}
			return run(ctx, cmd)
		}
	}
	return &cli.Command{
		Name:  "service",
		Usage: "run the server in the background (Linux, systemd)",
		Commands: []*cli.Command{
			{
				Name:  "install",
				Usage: "install or update the systemd user service and start it",
				Description: "Saves the TALLY_* settings of this shell in the unit, except TALLY_TOKEN and TALLY_URL.\n" +
					"Example: TALLY_LISTEN=127.0.0.1:7484 tally service install",
				Action: linux(installService),
			},
			{Name: "uninstall", Usage: "stop and remove the service, keeping its data", Action: linux(uninstallService)},
		},
	}
}

func unitPath() (string, error) {
	dir, err := os.UserConfigDir()
	return filepath.Join(dir, "systemd", "user", unitName), err
}

func unit(binary string, environ []string) string {
	// systemd expands % and, inside quotes, reads backslash escapes.
	quote := func(s string) string {
		return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`, `%`, `%%`).Replace(s) + `"`
	}
	var settings strings.Builder
	for _, entry := range environ {
		name, _, _ := strings.Cut(entry, "=")
		carried := strings.HasPrefix(name, "TALLY_") && name != "TALLY_TOKEN" && name != "TALLY_URL"
		if carried || name == "OPENCODE_DB" || name == "XDG_DATA_HOME" || name == "XDG_STATE_HOME" {
			settings.WriteString("Environment=" + quote(entry) + "\n")
		}
	}
	return "[Unit]\nDescription=Tally server\n\n[Service]\nExecStart=" + strings.ReplaceAll(quote(binary), "$", "$$") + " serve\n" + settings.String() +
		"Restart=always\nRestartSec=5\nUMask=0077\n\n[Install]\nWantedBy=default.target\n"
}

func installService(ctx context.Context, cmd *cli.Command) error {
	if os.Getenv("TALLY_TOKEN") != "" {
		return errors.New("unset TALLY_TOKEN first: the service keeps its own token in its state directory")
	}
	binary, err := os.Executable()
	if err != nil {
		return err
	}
	path, err := unitPath()
	if err != nil {
		return err
	}
	if err := store.WriteBytes(path, []byte(unit(binary, os.Environ()))); err != nil {
		return err
	}
	for _, args := range [][]string{{"daemon-reload"}, {"enable", unitName}, {"restart", unitName}} {
		if err := systemctl(ctx, args...); err != nil {
			return err
		}
	}
	fmt.Fprintln(cmd.Root().Writer, "Tally is running as "+unitName+". Logs: journalctl --user -u tally")
	linger, err := exec.CommandContext(ctx, "loginctl", "show-user", fmt.Sprint(os.Getuid()), "--property=Linger", "--value").Output()
	if err == nil && strings.TrimSpace(string(linger)) == "no" {
		fmt.Fprintln(cmd.Root().Writer, "It stops when you log out. To keep it running: loginctl enable-linger")
	}
	return nil
}

func uninstallService(ctx context.Context, _ *cli.Command) error {
	path, err := unitPath()
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); err != nil {
		return errors.New("the Tally service is not installed")
	}
	if err := systemctl(ctx, "disable", "--now", unitName); err != nil {
		return err
	}
	if err := os.Remove(path); err != nil {
		return err
	}
	return systemctl(ctx, "daemon-reload")
}

func systemctl(ctx context.Context, args ...string) error {
	output, err := exec.CommandContext(ctx, "systemctl", append([]string{"--user"}, args...)...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl --user %s: %s", strings.Join(args, " "), strings.TrimSpace(string(output)))
	}
	return nil
}
