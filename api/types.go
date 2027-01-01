// Package api is the wire contract between Tally servers and their clients.
// openapi.yaml describes the same contract for other languages; the httpapi
// tests validate real responses against it.
package api

import (
	_ "embed"
	"time"
)

// SchemaVersion changes when a State change would break an existing client.
const SchemaVersion = 1

//go:embed openapi.yaml
var OpenAPI []byte

type State struct {
	SchemaVersion int            `json:"schemaVersion"`
	GeneratedAt   time.Time      `json:"generatedAt"`
	MachineID     string         `json:"machineId"`
	Machines      []Machine      `json:"machines"`
	Subscriptions []Subscription `json:"subscriptions"`
	// Pins lists the subscriptions a compact display shows, in order.
	Pins []string `json:"pins"`
}

type Connection string

const (
	ConnectionLocal   Connection = "local"
	ConnectionOnline  Connection = "online"
	ConnectionOffline Connection = "offline"
)

// The icons a machine can have.
const (
	IconLaptop      = "laptop"
	IconDesktop     = "desktop"
	IconMini        = "mini"
	IconWorkstation = "workstation"
	IconServer      = "server"
	IconCloud       = "cloud"
)

var MachineIcons = []string{IconLaptop, IconDesktop, IconMini, IconWorkstation, IconServer, IconCloud}

// MachineProfile is how a machine appears in every client.
type MachineProfile struct {
	// Name is empty to use the machine's DefaultName.
	Name string `json:"name"`
	Icon string `json:"icon"`
}

type Machine struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// DefaultName is what the machine is called when nobody chose a name.
	DefaultName string `json:"defaultName"`
	Icon        string `json:"icon"`
	OS          string `json:"os"`
	Version     string `json:"version"`
	// Connection is how the answering server reaches this machine. An offline
	// machine shows what it last reported, at LastSeenAt.
	Connection Connection `json:"connection"`
	LastSeenAt *time.Time `json:"lastSeenAt"`
	// Problem says why a linked machine cannot be reached.
	Problem  *Fault     `json:"problem"`
	OpenCode OpenCode   `json:"openCode"`
	Logins   []Login    `json:"logins"`
	Failover []Failover `json:"failover"`
}

// FailoverSettings says when a machine may leave a nearly used-up account for
// another one of the same integration.
type FailoverSettings struct {
	Enabled bool `json:"enabled"`
	// ThresholdPercent is the remaining allowance at which an account counts as
	// used up.
	ThresholdPercent float64 `json:"thresholdPercent"`
	// LoginIDs are the accounts it may switch to, best first.
	LoginIDs []string `json:"loginIds"`
}

type Failover struct {
	Integration string `json:"integration"`
	FailoverSettings
	// SleepingUntil is when enabled failover wakes after a manual switch.
	SleepingUntil *time.Time `json:"sleepingUntil,omitempty"`
	// NextLoginID is where failover would go now. Nil when it is off or sleeping, nothing
	// listed has allowance, or the active account is an API key.
	NextLoginID *string         `json:"nextLoginId"`
	Last        *FailoverSwitch `json:"last"`
	// Problem says why a needed switch has not happened.
	Problem *Fault `json:"problem"`
}

type FailoverSwitch struct {
	At          time.Time `json:"at"`
	FromLoginID string    `json:"fromLoginId"`
	ToLoginID   string    `json:"toLoginId"`
	Reason      string    `json:"reason"`
}

// OpenCode reports whether the machine's credential database can be read.
// When it cannot, Logins holds the last successful read.
type OpenCode struct {
	ReadAt *time.Time `json:"readAt"`
	Error  *Fault     `json:"error"`
}

type Login struct {
	ID             string `json:"id"`
	SubscriptionID string `json:"subscriptionId"`
	Integration    string `json:"integration"`
	Label          string `json:"label"`
	Active         bool   `json:"active"`
	// NeedsSignIn means this machine holds no token for the login, or the
	// provider refuses the one it has. Other machines' logins do not count.
	NeedsSignIn bool `json:"needsSignIn"`
	// Notice says what a person must do, and where, when the login needs a
	// sign-in or will need one within days.
	Notice *string `json:"notice"`
}

type Kind string

const (
	KindSubscription Kind = "subscription"
	KindAPIKey       Kind = "api_key"
)

type Subscription struct {
	ID       string `json:"id"`
	Provider string `json:"provider"`
	Kind     Kind   `json:"kind"`
	Name     string `json:"name"`
	// Identified is false until the provider has confirmed which account this
	// is. An unidentified subscription cannot be matched across machines.
	Identified bool    `json:"identified"`
	Plan       *string `json:"plan"`
	Usage      *Usage  `json:"usage"`
	Reading    Reading `json:"reading"`
	// Color is an index into the clients' account palette.
	Color int `json:"color"`
	// Merged are the other subscriptions a person has marked as this account.
	Merged    []Merged        `json:"merged"`
	Warmup    *Warmup         `json:"warmup"`
	LastReset *ResetOperation `json:"lastReset"`
}

type Merged struct {
	ID string `json:"id"`
	// Name is empty while no machine reports this subscription.
	Name string `json:"name"`
}

// WarmupSettings starts a new 5-hour window with one short message as soon as
// the previous window ends.
type WarmupSettings struct {
	Enabled bool   `json:"enabled"`
	Model   string `json:"model"`
	// StartTime is the earliest local time of day, as HH:MM, or null for any.
	StartTime *string `json:"startTime"`
}

type Warmup struct {
	WarmupSettings
	// MachineID is the one machine that sends this subscription's warm-ups.
	MachineID     string     `json:"machineId"`
	NextAt        *time.Time `json:"nextAt"`
	LastAttemptAt *time.Time `json:"lastAttemptAt"`
	Message       string     `json:"message"`
	// NeedsAttention means warm-ups stopped until a person saves them again.
	NeedsAttention bool `json:"needsAttention"`
}

type Model struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type Models struct {
	Models []Model `json:"models"`
}

// ResetCredit is a banked reset the provider granted.
type ResetCredit struct {
	ID        string     `json:"id"`
	Title     string     `json:"title"`
	Available bool       `json:"available"`
	ExpiresAt *time.Time `json:"expiresAt"`
}

type ResetCredits struct {
	Credits []ResetCredit `json:"credits"`
}

type ResetState string

const (
	ResetPending        ResetState = "pending"
	ResetConfirmed      ResetState = "confirmed"
	ResetNothingToReset ResetState = "nothing_to_reset"
	ResetNoCredit       ResetState = "no_credit"
	ResetFailed         ResetState = "failed"
	// ResetUnknown means the credit may have been spent. It blocks further
	// resets of the subscription until a person acknowledges it.
	ResetUnknown ResetState = "unknown"
)

type ResetRequest struct {
	// OperationID is a UUID the client chooses. Repeating a request with the
	// same ID on the same machine returns the first result and never spends
	// another credit.
	OperationID    string  `json:"operationId"`
	SubscriptionID string  `json:"subscriptionId"`
	CreditID       *string `json:"creditId"`
}

type ResetOperation struct {
	ID             string     `json:"id"`
	MachineID      string     `json:"machineId"`
	SubscriptionID string     `json:"subscriptionId"`
	CreditID       *string    `json:"creditId"`
	State          ResetState `json:"state"`
	CreatedAt      time.Time  `json:"createdAt"`
	UpdatedAt      time.Time  `json:"updatedAt"`
	Acknowledged   bool       `json:"acknowledged"`
	Error          *Fault     `json:"error"`
}

// Blocking reports whether another reset must wait for this one.
func (r *ResetOperation) Blocking() bool {
	return r != nil && (r.State == ResetPending || r.State == ResetUnknown && !r.Acknowledged)
}

// Reading describes how current Usage is. API keys are never read.
type Reading struct {
	ObservedAt    *time.Time `json:"observedAt"`
	NextAttemptAt *time.Time `json:"nextAttemptAt"`
	Stale         bool       `json:"stale"`
	Error         *Fault     `json:"error"`
}

type Usage struct {
	Windows         []Window    `json:"windows"`
	ExtraUsage      *ExtraUsage `json:"extraUsage"`
	Credits         *Credits    `json:"credits"`
	ResetsAvailable *int        `json:"resetsAvailable"`
}

type Scope string

const (
	ScopeAccount Scope = "account"
	ScopeModel   Scope = "model"
	ScopeOther   Scope = "other"
)

type Window struct {
	ID              string     `json:"id"`
	Label           string     `json:"label"`
	Scope           Scope      `json:"scope"`
	Overview        bool       `json:"overview"`
	DurationSeconds *float64   `json:"durationSeconds"`
	UsedPercent     *float64   `json:"usedPercent"`
	ResetsAt        *time.Time `json:"resetsAt"`
	// ObservedAt can be newer than the whole reading, because a model response
	// may report one window only.
	ObservedAt *time.Time `json:"observedAt"`

	// The remaining fields are derived when State is built.

	RemainingPercent *float64 `json:"remainingPercent"`
	// ResetPassed means the reading predates the window's reset.
	ResetPassed bool `json:"resetPassed"`
	// RunsOutAt is set when usage at the average pace so far reaches the limit
	// before the window resets.
	RunsOutAt *time.Time `json:"runsOutAt"`
}

type ExtraUsage struct {
	Enabled *bool  `json:"enabled"`
	Used    *Money `json:"used"`
	Limit   *Money `json:"limit"`
}

type Money struct {
	Amount   string `json:"amount"`
	Currency string `json:"currency"`
}

type Credits struct {
	Balance   *string `json:"balance"`
	Unlimited bool    `json:"unlimited"`
}

// Fault is an error a person can act on. It never contains a credential.
type Fault struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (f *Fault) Error() string { return f.Message }

// Activity is what one machine's OpenCode recorded over the last 30 local days.
// It belongs to a provider, never to an account, because OpenCode does not
// record which account a request used.
type Activity struct {
	MachineID string    `json:"machineId"`
	ScannedAt time.Time `json:"scannedAt"`
	Timezone  string    `json:"timezone"`
	// PricesAt is when API prices were last read, or null before the first read.
	PricesAt *time.Time    `json:"pricesAt"`
	Days     []ActivityDay `json:"days"`
}

type ActivityDay struct {
	Date    string          `json:"date"`
	Entries []ActivityEntry `json:"entries"`
}

type ActivityEntry struct {
	Provider string `json:"provider"`
	Model    string `json:"model"`
	Requests int    `json:"requests"`
	Tokens   Tokens `json:"tokens"`
	// EstimatedCost is the tokens at API prices in USD, not a charge. It covers
	// Requests minus UnpricedRequests.
	EstimatedCost    float64 `json:"estimatedCost"`
	UnpricedRequests int     `json:"unpricedRequests"`
}

type Tokens struct {
	Input      float64 `json:"input"`
	Output     float64 `json:"output"`
	Reasoning  float64 `json:"reasoning"`
	CacheRead  float64 `json:"cacheRead"`
	CacheWrite float64 `json:"cacheWrite"`
}

type SwitchRequest struct {
	LoginID string `json:"loginId"`
}

// ThreadPin is the account one OpenCode thread uses instead of the active one.
// Its subagents use it too.
type ThreadPin struct {
	SessionID string `json:"sessionId"`
	// T3ThreadID is the T3 Code thread that runs the session, if one does.
	T3ThreadID  *string `json:"t3ThreadId"`
	Title       string  `json:"title"`
	Integration string  `json:"integration"`
	// LoginID is empty while every account of the pin is used up and the thread
	// follows the active one.
	LoginID string `json:"loginId"`
	// BackupLoginIDs are where the thread goes when its account is used up, best
	// first.
	BackupLoginIDs []string `json:"backupLoginIds"`
	// PreferredLoginIDs are the accounts the thread left because they were used
	// up, best first. It returns to one that has allowance again.
	PreferredLoginIDs []string `json:"preferredLoginIds"`
	// ActiveAt is the time of the thread's last message.
	ActiveAt time.Time `json:"activeAt"`
	Archived bool      `json:"archived"`
}

type ThreadPins struct {
	Pins []ThreadPin `json:"pins"`
}

type ThreadPinRequest struct {
	LoginID        string   `json:"loginId"`
	BackupLoginIDs []string `json:"backupLoginIds"`
}

type PinsRequest struct {
	SubscriptionIDs []string `json:"subscriptionIds"`
}

// SubscriptionUpdate changes only the fields that are present. An empty SameAs
// separates a subscription that was marked as another one.
type SubscriptionUpdate struct {
	Color  *int    `json:"color,omitempty"`
	SameAs *string `json:"sameAs,omitempty"`
}

// Observation is what a client saw a provider say about a login: usage in its
// response headers, which updates windows Tally already knows, or a refusal.
type Observation struct {
	LoginID string           `json:"loginId"`
	Windows []ObservedWindow `json:"windows"`
	// RenewalRefused means the provider refused to renew the login's token.
	RenewalRefused bool `json:"renewalRefused,omitempty"`
}

type ObservedWindow struct {
	ID          string     `json:"id"`
	UsedPercent float64    `json:"usedPercent"`
	ResetsAt    *time.Time `json:"resetsAt"`
}

type Access string

const (
	AccessRead Access = "read"
	AccessFull Access = "full"
)

type PairingCodeRequest struct {
	Access Access `json:"access"`
}

type PairingCode struct {
	Code      string    `json:"code"`
	ExpiresAt time.Time `json:"expiresAt"`
}

type PairRequest struct {
	Code string `json:"code"`
	Name string `json:"name"`
	// MachineID is set when the new client is another Tally server.
	MachineID string `json:"machineId,omitempty"`
	// Cookie asks for a browser session cookie instead of a token in the body.
	Cookie bool `json:"cookie,omitempty"`
}

type PairResponse struct {
	ClientID    string  `json:"clientId"`
	Token       *string `json:"token"`
	Access      Access  `json:"access"`
	MachineID   string  `json:"machineId"`
	MachineName string  `json:"machineName"`
}

// Client is a program or person holding its own token for this server.
type Client struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	Access    Access     `json:"access"`
	CreatedAt *time.Time `json:"createdAt"` // nil for the owner
	// MachineID is set when the client is a linked server.
	MachineID *string `json:"machineId"`
}

type Clients struct {
	Clients []Client `json:"clients"`
}

type LinkRequest struct {
	URL  string `json:"url"`
	Code string `json:"code"`
}

type ErrorResponse struct {
	Error Fault `json:"error"`
}
