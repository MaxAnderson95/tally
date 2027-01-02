package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/urfave/cli/v3"

	"github.com/MaxAnderson95/tally/api"
)

func state(ctx context.Context) (api.State, error) {
	var state api.State
	answer, err := request(ctx, http.MethodGet, "/api/v2/state", nil)
	if err != nil {
		return state, err
	}
	return state, json.Unmarshal(answer, &state)
}

// machine finds one by ID, name or default name; an empty name is the server's own.
func machine(s api.State, name string) (api.Machine, error) {
	var found []api.Machine
	for _, m := range s.Machines {
		if m.ID == name || strings.EqualFold(m.Name, name) || strings.EqualFold(m.DefaultName, name) || name == "" && m.ID == s.MachineID {
			found = append(found, m)
		}
	}
	if len(found) != 1 {
		return api.Machine{}, fmt.Errorf("%d machines match %q: use an ID from `tally status --json`", len(found), name)
	}
	return found[0], nil
}

func switchAccount(ctx context.Context, cmd *cli.Command) error {
	if cmd.Args().Len() != 1 {
		return errors.New("switch needs one account name or login ID")
	}
	s, err := state(ctx)
	if err != nil {
		return err
	}
	m, err := machine(s, cmd.String("machine"))
	if err != nil {
		return err
	}
	name, provider := cmd.Args().First(), cmd.String("provider")
	var found []api.Login
	for _, l := range m.Logins {
		if (l.ID == name || strings.EqualFold(l.Label, name)) && (provider == "" || l.Integration == provider) {
			found = append(found, l)
		}
	}
	if len(found) == 0 {
		for _, sub := range s.Subscriptions {
			if sub.Provider == "antigravity" && (provider == sub.Provider || provider == "" && strings.EqualFold(sub.Name, name)) {
				return errors.New("cannot switch to an Antigravity account: Tally only shows its quotas")
			}
		}
	}
	if len(found) != 1 {
		return fmt.Errorf("%d accounts on %s match %q: add --provider or use a login ID from `tally status --json`", len(found), m.Name, name)
	}
	return show(ctx, cmd, http.MethodPost, "/api/v2/machines/"+m.ID+"/active", api.SwitchRequest{LoginID: found[0].ID})
}

func wakeFailover(ctx context.Context, cmd *cli.Command) error {
	if cmd.Args().Len() != 1 {
		return errors.New("wake needs one provider ID")
	}
	s, err := state(ctx)
	if err != nil {
		return err
	}
	m, err := machine(s, cmd.String("machine"))
	if err != nil {
		return err
	}
	for _, rule := range m.Failover {
		if rule.Integration == cmd.Args().First() {
			return show(ctx, cmd, http.MethodPost, "/api/v2/machines/"+m.ID+"/failover/"+url.PathEscape(rule.Integration)+"/wake", nil)
		}
	}
	return fmt.Errorf("no provider %q on %s", cmd.Args().First(), m.Name)
}

func unlink(ctx context.Context, cmd *cli.Command) error {
	if cmd.Args().Len() != 1 {
		return errors.New("unlink needs one machine name or ID")
	}
	s, err := state(ctx)
	if err != nil {
		return err
	}
	m, err := machine(s, cmd.Args().First())
	if err != nil {
		return err
	}
	return show(ctx, cmd, http.MethodDelete, "/api/v2/links/"+m.ID, nil)
}

func pair(ctx context.Context, cmd *cli.Command) error {
	access := api.AccessFull
	if cmd.Bool("read-only") {
		access = api.AccessRead
	}
	answer, err := request(ctx, http.MethodPost, "/api/v2/pairing-codes", api.PairingCodeRequest{Access: access})
	if err != nil {
		return err
	}
	if cmd.Bool("json") {
		_, err := cmd.Root().Writer.Write(answer)
		return err
	}
	var code api.PairingCode
	if err := json.Unmarshal(answer, &code); err != nil {
		return err
	}
	_, err = fmt.Fprintf(cmd.Root().Writer, "%s\n\nWorks once, until %s.\nBrowser: open the server's address and enter the code.\nServer:  tally link URL %s\n",
		code.Code, code.ExpiresAt.Local().Format(time.Kitchen), code.Code)
	return err
}
