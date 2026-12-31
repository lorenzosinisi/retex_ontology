# RetexOntology

![Your agents stop guessing: onto what-if and onto can in a terminal](docs/screenshots/hero.png)

An ontology for a company or a project that any AI agent can use, reasoned over with
[Retex](https://github.com/lorenzosinisi/retex).

## Add it to your project with an AI agent

Open your coding agent (Claude Code, Cursor, Codex…) in the project you want to model and
paste this prompt:

```text
Add an ontology to this project with RetexOntology
(https://github.com/lorenzosinisi/retex_ontology).

1. Install the `onto` command. It needs Elixir 1.18 or later: check `elixir --version`,
   and if it's older, use a version manager (asdf, mise) to get 1.18+ rather than
   changing the system install. Then run:
     mix escript.install github lorenzosinisi/retex_ontology --force
   Make sure the escripts folder it prints is on my PATH, and that `onto help` runs.
2. In this project's root, run `onto init "<project name>"` and `onto skill`.
   This creates ontology/ and installs the skill in .claude/skills/ontology.
3. Read .claude/skills/ontology/SKILL.md and references/modeling.md, and follow them.
4. Before modeling anything, propose three to five questions the ontology should answer
   or actions it should guard, based on what you see in the code, and ask me to pick.
5. Read the code, `define` only the classes and properties those questions need, and
   show me the draft. Then `assert` facts in batches, each with a source I can check
   (file:line). Ask me before adding any rule or action: they're policy.
6. Run `onto validate`, answer my questions with `onto query`, and tell me what you
   found. Don't commit or push anything without asking.
```

Prefer to do it by hand? See [Install](#install) below.

It records what exists, how it connects, which rules apply and who may do what. The Rete
network infers what follows. Agents then ask instead of guessing:

```console
$ cd examples/acme
$ onto what-if AA284 delay_minutes 180
Newly inferred:
- AA285 at_risk true
- AA286 at_risk true

$ onto can swap_aircraft AA284 --as ana --param aircraft=I-ACMC
NEEDS APPROVAL from maintenance control: swap_aircraft AA284 by ana
```

### See it on a CRM

The screenshots below come from [`examples/crm`](examples/crm), a small sales model.
Run `cd examples/crm` and try the same commands. The landing page they're taken from is
[`docs/index.html`](docs/index.html).

**One rule, every deal it touches.** When Jane leaves, both deals she champions are
inferred at risk, including the one at Acme's EU subsidiary.

![A rule marks both of Jane's deals at risk](docs/screenshots/rule.png)

**Policy in one place.** Agents call `can` before they act, as the person they act for.

![apply_discount: allowed, needs approval, denied](docs/screenshots/guarded-actions.png)

**How it works.**

![Model, record, infer, ask](docs/screenshots/how-it-works.png)

You can use it four ways, all on the same two files:

| | |
|---|---|
| **Skill** | `onto skill` installs instructions for agents that read `SKILL.md` |
| **MCP server** | `onto mcp`, over stdio |
| **Command line** | `onto help` |
| **Elixir library** | `RetexOntology`, see below |

## Install

Needs Elixir 1.18 or later.

```sh
mix deps.get && mix escript.build && mix escript.install   # puts onto in ~/.mix/escripts
```

Then, in the project you want to model:

```sh
onto init "My company"
onto skill                   # .claude/skills; or: onto skill path/to/skills
```

and ask your agent: *"Create an ontology of this project."*

For MCP, add this to the client's configuration (`.mcp.json`, or its equivalent):

```json
{"mcpServers": {"ontology": {"command": "onto", "args": ["mcp", "--dir", "/path/to/ontology"]}}}
```

The server handles both the stateless 2026-07-28 protocol and clients that open with `initialize`.

## Files

```
ontology/schema.json    classes, properties, rules, actions
ontology/facts.jsonl    one recorded fact per line, with its source
```

Keep them in git, so that a change to the shared model gets reviewed like code. Inferred
facts are never stored. The format is described in
[`skills/ontology/references/modeling.md`](skills/ontology/references/modeling.md).

## Tools

`overview`, `describe`, `query`, `explain`, `what_if`, `can` and `validate` only read.
`assert`, `retract` and `define` write. Over MCP the names start with `ontology_`.

`assert` refuses facts that don't fit the model. Facts that break a rule need an explicit
`accept_violations`.

## From Elixir

```elixir
alias RetexOntology.{Action, Store}

{:ok, store} = Store.open("ontology")
{:ok, rows} = RetexOntology.query(store.onto, [["?s", "tier", "<=", 1], ["not", "?s", "owned_by", "_"]])
{:ok, diff} = RetexOntology.what_if(store.onto, [{"payments", "status", "down"}])

# Guard the code that performs an action, with the authenticated user as the actor
{:ok, %{verdict: :allowed}} =
  Action.check(store.onto, "deploy", "checkout", actor: user.id, params: %{"version" => "1.4"})

# Feed your own Retex or NeuralBridge rules
RetexOntology.to_wmes(store.onto) |> Enum.reduce(network, &Retex.add_wme(&2, &1))
```

## How it uses Retex

Class and property axioms and your rules compile to one network, built with Retex's graph,
WMEs, traversal and `Retex.Protocol.Activation`. The library adds its own pattern, join and
production nodes, because `Retex.add_production/2` (0.1.11) loses matches when a rule joins
across entities:

```elixir
# ?p team ?t, ?t owner ?o
# facts: ann team pay, bob team tax, pay owner zed, tax owner yan
# Retex 0.1.11: [ann -> zed]        expected: [ann -> zed, bob -> yan]
```

## Limits

- **`can` advises; it doesn't enforce.** An agent with a shell can skip it, or name another
  actor. To enforce it, call `Action.check/4` in the code that performs the action.
- Whoever can write the files can change the rules. Protect `schema.json` with code review.
- "No match" means "not recorded".
- Retracting rebuilds the network. So does changing the schema.
- Two processes writing at the same instant can overwrite each other on `retract`,
  `replace` and `define`. Plain `assert` appends.
- `transitive` stores every pair, so long dense chains get large.

## Development

`mix test`. The example in `examples/acme` doubles as the test fixture.
