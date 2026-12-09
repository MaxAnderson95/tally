# Copilot Enterprise usage APIs

Inspected 2026-11-23. GitHub's supported REST APIs can report monthly enterprise and individual Copilot AI credit consumption. A separate API reports an effective per-user limit when one applies and the credential can see it. No documented REST endpoint found in this review returns the enterprise-wide included pool's capacity or remaining balance. This revisits the September [credential spike](../RESEARCH.md#github-copilot) without changing Tally's scope.

## Enterprise pool

Use `GET /enterprises/{enterprise}/settings/billing/ai_credit/usage` with explicit `year`, `month`, and `product=Copilot`, without `organization`, `user`, or `cost_center_id` filters for the enterprise total. The report includes `grossQuantity`, `discountQuantity`, `netQuantity`, and their dollar counterparts. GitHub describes the AI credit report as covering included-pool consumption and additional usage spend. Report total credits used, discounted credits, and net metered spend separately. The generic billing summary also contains license charges, so summing all Copilot summary rows is incorrect. The `premium_request/usage` endpoint is a different meter. [1] [2]

The included allowance is 1,900 credits per Copilot Business license and 3,900 per Copilot Enterprise license, pooled at the billing entity. The pool resets on the first of the month at 00:00 UTC. Additions increase capacity mid-cycle; removals decrease it at the next cycle. The preview seat-assignment API provides billed seats and `plan_type`, which can support an estimate, but it can return more than one assignment per person and the current roster alone does not establish the billing-cycle entitlement. The aggregate billing report has no capacity field. Report consumption without a remaining percentage unless an authoritative monthly capacity is available. An enterprise spending budget caps metered charges and cannot supply the included-pool denominator. [1] [3] [4] [5]

A cost center can have a separate cap on how much it draws from the included pool. The [cost centers API][6] exposes `ai_credit_pool_enabled` and `ai_credit_pool_state.{target_amount,current_amount}`. Those fields describe that cost center, not the entire enterprise. [4]

## Individual consumption and limit

Add `user={githubLogin}` to the enterprise AI credit usage report for month-to-date consumption for that user. GitHub's `/users/{username}/settings/billing/...` endpoints report personally purchased usage and exclude enterprise-billed Copilot seats. The Copilot usage metrics reports also have `ai_credits_used`, but GitHub describes it as an analytics signal rather than a billed total. Use the billing report for Tally. [1] [7]

Use `GET /enterprises/{enterprise}/settings/billing/budgets?user={githubLogin}` to look up `effective_budget.{id,budget_amount,consumed_amount}`. Verify the effective budget's ID refers to an `ai_credits` user-level budget before displaying it. An individual override takes precedence over the cost center's per-user default, which takes precedence over the enterprise-wide per-user default. Those limits count both included and paid consumption and always enforce a hard stop. The API expresses budgets in USD; at $0.01 per credit, a $30 limit is 3,000 AI credits. Use the budget's own `consumed_amount` as the numerator for the budget meter. A zero-dollar limit is blocked; an absent budget without verified visibility is unknown. [3] [4] [8]

For a known universal or cost center per-user budget, `GET /enterprises/{enterprise}/settings/billing/budgets/{budget_id}/user-states?user={githubLogin}` exposes `consumed_amount`, `target_amount`, and `override_budget_id`. GitHub documents that threshold filters compare against the universal amount even when an individual override exists. GitHub's personal Copilot settings page also shows the user's usage against their applicable limit, or usage alone when there is no limit. The settings page is a manual reference; this review found no documented member-only REST equivalent for an enterprise-funded seat. [8] [9] [10]

## Live verification

Read-only GitHub REST requests on 2026-11-23 used Max's existing work `gh` OAuth login and API version `2026-03-10`. No billing amount, private user list, or credential is included here.

| Request | Observed result |
| --- | --- |
| Enterprise AI credit usage, November 2026, `product=Copilot` | HTTP 200 with credit quantities and no pool-capacity field |
| Same enterprise report with `user` set to Max's work login | HTTP 200 with the user filter applied and Copilot credit usage |
| Enterprise budgets with the user filter, including individual, cost center per-user, and enterprise-wide per-user scopes | HTTP 200 with no visible per-user budgets and no `effective_budget`; cannot tell whether a cap is absent or hidden from this credential |
| Enterprise Copilot seat assignments | HTTP 404 with this credential; seat-derived denominator unverified |
| Organization AI credit usage for the seat-granting organization | HTTP 200 for org-wide usage; HTTP 403 with a user filter, which GitHub attributed to the organization being enterprise-owned |

The [September spike](../RESEARCH.md#github-copilot) found that OpenCode's stored Copilot device token carried `read:user` and could not read organization billing. This study did not retest or expand that token. GitHub documents an enterprise-installed GitHub App with read-only **Enterprise billing** permission for both usage and budgets. Enterprise owners, billing managers, and qualifying custom roles can also view enterprise user-level budgets; org admins only have budget visibility for organizations and repositories they administer. GitHub's usage-reporting guide documents classic PATs and excludes fine-grained PATs for those endpoints. The live checks establish what the existing work OAuth login can read; they do not verify a new PAT or App installation. [1] [2] [8] [11]

## Tally implications

Start with an opt-in, read-only Copilot integration. A single Account can show personal month-to-date credits and, when readable, the personal hard limit. Show enterprise consumption separately as shared context, with no remaining percentage unless Tally has a verified capacity. Keep the OpenCode Account identity separate from the billing credential and make the enterprise an explicit setting. [Tally's runtime decision](../adr/0001-single-app-runtime.md) relies on OpenCode-owned credentials today, so approving a separate billing credential is a scope decision.

The next live check is to compare the effective-budget response using an authorized enterprise billing reader with the work account's Copilot settings, ideally for an existing capped user. No budget creation or change is required.

[1]: https://docs.github.com/en/enterprise-cloud@latest/rest/billing/usage?apiVersion=2026-03-10#get-billing-ai-credit-usage-report-for-an-enterprise
[2]: https://docs.github.com/en/billing/tutorials/automate-usage-reporting
[3]: https://docs.github.com/en/copilot/concepts/billing-and-usage/organizations-and-enterprises/billing
[4]: https://docs.github.com/en/copilot/concepts/billing-and-usage/organizations-and-enterprises/budgets
[5]: https://docs.github.com/en/enterprise-cloud@latest/rest/copilot/copilot-user-management?apiVersion=2026-03-10#list-all-copilot-seat-assignments-for-an-enterprise
[6]: https://docs.github.com/en/enterprise-cloud@latest/rest/billing/cost-centers?apiVersion=2026-03-10#get-a-cost-center-by-id
[7]: https://github.blog/changelog/2026-06-19-ai-credits-consumed-per-user-now-in-the-copilot-usage-metrics-api/
[8]: https://docs.github.com/en/enterprise-cloud@latest/rest/billing/budgets?apiVersion=2026-03-10#get-all-budgets
[9]: https://docs.github.com/en/enterprise-cloud@latest/rest/billing/budgets?apiVersion=2026-03-10#get-user-states-for-a-multi-user-budget
[10]: https://docs.github.com/en/copilot/how-tos/manage-and-track-spending/monitor-ai-usage
[11]: https://docs.github.com/en/enterprise-cloud@latest/rest/authentication/permissions-required-for-github-apps#enterprise-permissions-for-enterprise-billing
