# Desktop release channels

Stable remains the default on upgrade and fresh install. Development is a per-installation opt-in for future updates. It does not change authorization, assistant addresses or the Cloud Bridge account. Returning to Stable waits for the next higher stable build. It does not downgrade an app or undo a download already in progress.

## Before launching the picker

Publish a signed appcast-development.xml on mac-relay.com before distributing a build with the picker. For initial seeding or when no preview is available, serve the current verified stable signed feed bytes there. Refresh that copy after each stable release when it supersedes the latest preview. Verify both URLs and signatures. Test switching in both directions on a disposable Mac with auto-download on and off.

## Development builds

1. Allocate a strictly increasing numeric build above all previous stable and preview builds. Set HISTORIC_MAX_BUILD to that previous maximum. Use a marketing version such as 2.0.0-dev.1. Use scripts/publish-release.sh with the same signing, notarization, verification and explicit approval as a stable build. The release script marks suffixed versions as GitHub prereleases and keeps them off Latest. A public prerelease can still be downloaded manually.
2. Run scripts/generate-appcast.sh --env prod --channel development with the matching --version, --build-number, --dmg and --out ending in appcast-development.xml. This uses the installed app’s signing key and a development channel tag. Never use staging credentials for an installed production app.
3. Verify the GitHub download digest, version, tag, signed feed and enclosure. Limit the site diff to site/public/appcast-development.xml. Do not run the stable homepage, Cask or download update. Verify stable feed and Latest are unchanged after release.
4. Smoke-test the preview on an opted-in Mac and verify that a Stable installation skips the same preview. To stop distribution, restore a known-good signed feed. For installed preview users publish a corrected higher build.

## MCP deployment

Use the staging MCP origin only with dedicated test identities and a staging tunnel. The installed app update choice never moves existing connections between environments. Promote a tested immutable gateway image after approval. Compare serverInfo.version and /docs release against the intended channel, then exercise an existing credential refresh and the previous protocol dates. Never change an existing plugin resource URL, issuer or client registration to advertise the release. Keep the last verified digest for rollback.
