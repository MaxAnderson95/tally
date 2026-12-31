# Tally

Tally shows what is left of the AI subscriptions Max uses in OpenCode on every machine, and changes which account each machine uses.

## Language

**Machine**: A computer running OpenCode and a Tally server. The active Login, the Failover rules, and the name and icon it has in every client belong to a Machine.

**Subscription**: One provider account, whichever Machines are signed in to it. Quota windows belong to a Subscription. An API key is a Subscription without quota windows. Screens call it an account.

**Login**: A Subscription's stored credential on one Machine, with the name it has in OpenCode there. Environment-only credentials are not Logins.
_Avoid_: credential, connection

**Signed out**: What a Login is when its provider refuses its token on that Machine, or OpenCode holds none. It says nothing about other Machines' Logins to the same Subscription. Only a new sign-in ends it.

**Active Login**: The Login that OpenCode uses by default for a provider on one Machine.

**Thread pin**: A choice of Login for one OpenCode thread, which overrides the Active Login. Its subagents and Delegates use it too. Distinct from **Pin**.

**Delegate**: A T3 Code thread that another thread started as its subagent. OpenCode sees it as an unrelated thread, so it can also have its own Thread pin.

**Backup**: A Login that a pinned thread moves to when its Subscription is nearly used up or its own Login is signed out. A Thread pin can name several, best first. The thread returns to a better Login of its pin after a reset.

**Pin**: A Subscription shown in the Mac menu bar with its remaining percentages. It controls nothing else.

**Link**: A connection from one Tally server to another that lets either answer for both Machines.

**Client**: An app, browser or server with its own token, made by pairing with a code.

**Failover**: Changing a Machine's Active Login automatically when its Subscription is nearly used up or it is signed out, and back to a better listed one after a reset or a new sign-in.
_Avoid_: load balancing

**Quota window**: A provider-defined usage allowance over a period, with its own remaining percentage and reset time.

**Warm-up**: One short request sent after a 5-hour quota window resets, so that the next window starts early.

**Banked reset**: An OpenAI reset credit that can be redeemed to restore eligible usage allowance. Availability and eligibility are distinct.

**Activity**: Token usage recorded by one Machine's OpenCode, with estimated costs. It is separate from provider-reported quota use and does not say which Subscription was used.

**OpenCode Go**: OpenCode's subscription service with 5-hour, weekly and monthly quota windows.

**OpenCode Zen**: OpenCode's per-token service billed against a prepaid balance. Tally shows its keys without a balance.

**Identity color**: The color that distinguishes a Subscription from others of the same provider, from a fixed six-color palette whose first color is monochrome. It never carries status meaning.
_Avoid_: status color, account color
