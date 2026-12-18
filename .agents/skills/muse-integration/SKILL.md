---
name: muse-integration
description: Connect Muse to the shared Neckardt Apps MCP and verify the Habit Practice link.
---

# Connect Muse to Neckardt Apps

1. Regular signed-in Neckardt Apps accounts use the same Muse registration. Muse’s public client uses S256 PKCE, token endpoint authentication `none`, and the exact HTTPS redirect URI shown in its **Connect** flow. [Shared OAuth registration](../../../apps/web/src/oauth/README.md#register-an-integration)
2. Configure Muse to request `openid` for the link. Follow the MCP server’s `resource_metadata` challenge to the issuer in `authorization_servers`. Use the `authorization_endpoint` and `token_endpoint` advertised in `{issuer}/.well-known/openid-configuration`. Supabase’s social sign-in endpoints authenticate users through an external provider.
3. Start **Connect** in Muse with its registered client ID. Muse generates the PKCE verifier and state. The user signs in with their own Neckardt Apps account, reviews Muse’s request, and selects **Allow** to approve the native OAuth connection.
4. In the connected Muse session, find `get_habit_practice_link` with `tools/list`, then call it with `{}`. Expect `https://apps.neckardt.com/recall/`. [Shared MCP tools](../../../apps/backend/supabase/functions/neckardt-apps-mcp/README.md)

The original Muse pilot discovered and called the link tool. The call returned the review URL, and that connection advertised no completion events. [Later release checks](DESIGN.md#release-verification)

**Optional Tasks and Habit Practice access.** After native OAuth consent, the user can open **Account → Manage connections**, review the offered apps for the intended Muse session, and select **Allow app access for Muse**. Once Muse refreshes that session’s token, run `tools/list` again to see the approved tools.
