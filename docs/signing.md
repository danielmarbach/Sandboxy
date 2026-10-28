# Commit signing

How `sbx-done` signs delivered commits on an always-on host without anyone at its screen. The agent in the
sandbox commits unsigned as `pi (<name>)`. `sbx-done` recreates those commits as you, signs them on the
host and pushes with your credentials. Nothing inside a sandbox can sign: it has no signing config and no
agent socket.

## Why not the 1Password app on the host

`op-ssh-sign` asks for approval on the host's own screen. Working remotely over Herdr, nobody sees that
prompt, so a delivery started by you or by an agent on the host waits until it times out. A 1Password
service account needs no approval: `op` reads the key with a token.

## Setup

Without `SBX_SIGNING_KEY_CMD`, `sbx-done` signs the way your git config says (`commit.gpgsign`), so any
signer git supports works. These steps set up the service-account route.

1. Install the CLI: `brew install 1password-cli`.
2. In 1Password, create a vault used for nothing else, e.g. `Sandbox Signing`. In it, create an SSH key item
   `git-signing` (Ed25519). Use a new key, not your everyday one.
3. On GitHub (Settings → SSH and GPG keys → New SSH key), add its public key (`ssh-ed25519 AAAA…`, not
   the `SHA256:` fingerprint) with **Key type: Signing Key**. The form defaults to Authentication Key,
   which would let the key push and wouldn't mark commits **Verified**.
4. On 1Password.com (Developer → Service accounts), create a service account with **read** access to
   `Sandbox Signing` only. Service accounts only see the vaults you grant, never your Private vault.
   Families and Business plans both have them; Families allows 1,000 reads a day.
5. Store the token in the host's login keychain. Don't use `security`'s own `-w` prompt: it silently cuts
   input at 128 characters, and the token is far longer. Read it hidden and pipe it in, so it stays out of
   the command line and shell history (`printf` is a builtin, so the token never shows up in `ps`):

   ```sh
   read -rs token
   printf 'add-generic-password -U -a %s -s op-sandbox-signing -w %s\n' "$USER" "$token" | security -i
   unset token
   ```

   `security find-generic-password -s op-sandbox-signing -w | wc -c` should print far more than 129.

6. In the host's shell profile:

   ```sh
   export SBX_SIGNING_KEY_CMD='OP_SERVICE_ACCOUNT_TOKEN=$(security find-generic-password -s op-sandbox-signing -w) op read "op://Sandbox Signing/git-signing/private key?ssh-format=openssh"'
   ```

   Panes and host agents started earlier don't have it: open a new pane or `source` the profile.

7. Keep `user.name` and `user.email` in the host's git config. The email must be verified on your GitHub
   account (the `…@users.noreply.github.com` address works). The host doesn't need `op-ssh-sign` or
   `commit.gpgsign`; `SBX_SIGNING_KEY_CMD` overrides the signing setup for `sbx-done`.

The keychain is readable from Herdr panes as long as the Herdr server was started in the GUI login (see
[remote access](remote-access.md)). A plain SSH shell can't read it.

## Check it

- In a Herdr pane on the host, this prints the key you added to GitHub. `unexpected end of JSON input`
  means the stored token is truncated (step 5):

  ```sh
  OP_SERVICE_ACCOUNT_TOKEN=$(security find-generic-password -s op-sandbox-signing -w) op read "op://Sandbox Signing/git-signing/public key"
  ```

- `curl -s https://api.github.com/users/<login>/ssh_signing_keys` lists the key;
  `…/users/<login>/keys` (authentication keys) doesn't.
- `sbx-done <name>` shows `delivered as <you>, signed via SBX_SIGNING_KEY_CMD`.
- The first pushed branch shows **Verified** on GitHub.

## Behaviour

- The key exists only in a throwaway ssh-agent for one `sbx-done` run (5 min lifetime, killed on exit). It
  is never written to disk.
- One `op read` per run that signs, which keeps service account rate limits out of the way.
- Each signing step (the key command, every recreated commit, the merge) fails after `SBX_SIGN_TIMEOUT`
  seconds (default 60) instead of hanging.

## Risks and revoking

- Anything running as you on the host can sign as you, including an agent on the host. The same is true
  of every option that signs without a click. Sandboxes can't: they have neither the token nor the agent.
- To revoke, delete the service account (stops `op read`) or remove the GitHub signing key (stops
  **Verified**). Rotating means a new key in the vault plus the new public key on GitHub.
- Commits show only you as author. If the agent's part should be visible, `sbx-done` would need a trailer
  such as `Assisted-by: pi`; it doesn't add one today.

## Alternatives considered

| Option | Why not |
|---|---|
| 1Password app + `op-ssh-sign` on the host | Approval prompt on a screen nobody watches. |
| Plain key file on the host | Works, but no audit trail and no central revoke; the key sits on disk. |
| Sign on the client machine | Needs fetching from the host and pushing from the client: a second workflow. |
| Signing inside the sandbox | Would hand the agent your signing identity; rejected. |
