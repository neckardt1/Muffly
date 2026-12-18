The [Muse integration skill](SKILL.md) documents how to connect and verify the read-only Habit Practice link. It points operators to the [shared OAuth registration guide](../../../apps/web/src/oauth/README.md#register-an-integration) so registration and consent have one source of truth.

## Release verification

- The hosted test used a synthetic account and stopped at the redirect to Muse’s registered callback, before exchanging the authorization code.
- In a disposable environment, two regular accounts completed the PKCE code exchange, approved Tasks and Habit Practice access, refreshed their session tokens, and called the MCP tools. [PR #91 verification](https://github.com/neckardt1/NeckardtApps/pull/91)
