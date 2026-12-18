# Review — pre-release test plan (local Qwen3-14B, 2026-12-18)

space
Okay, let's take a look at this pre-release test plan for cowcat.ai. The goal is to find missing major features, weak or flaky assertions, security gaps, and documentation gaps. Let's go through each section systematically.

First, the purpose of the test plan is to find bugs before release. The layers L0 to L5 cover various aspects from release consistency to manual checks. Let's look for any missing features.

The features listed in the Feature × automated coverage table include chat, agent tools, workspace memory, data mining, dispatcher, mobile, etc. But looking at the manual checks, there's a mention of Data Mining end-to-end with plan approval and a cited report. However, the automated tests mention `--research-test` and `--web-search-test` for Data Mining. But if the manual check is required, maybe there's a gap in automated coverage for that specific scenario.

Next, security gaps. The L1 layer uses `scan_release_privacy.py` to check for keys, private keys, paths, emails, device IDs. But what about encryption of sensitive data at rest? Or secure storage of credentials? Also, the 'Key storage / paths' test has `KeyStoreTest`, but maybe not covering all key management scenarios.

Documentation gaps. The manual checks mention GUI elements like window chrome, panes, Markdown/ANSI, keyboard shortcuts. Are these documented in user manuals or dev docs? Also, the known gaps mention GUI visual/Metal correctness, which might be a documentation gap if there's no guide on expected UI behavior.

Looking at the adversarial tests. For example, corrupt state and registry tests. But what about testing for privilege escalation or unauthorized access? Also, the 'Installer hygiene' check ensures the app passes privacy sweep, but maybe other installer checks like code signing, notarization, are they covered elsewhere?

In the manual checks, there's a note about notarization/Developer ID and Gatekeeper behavior. But if the test plan doesn't have an automated check for notarization, that's a gap. Also, mobile tests on physical devices are mentioned as not automated, which might be a documentation gap if there's no clear process for that.

Another point: the 'Oversized task' test checks for clean failure, but what about rate limiting or circuit breakers for API calls? Also, the 'Unknown model' test checks for JSON errors, but are there tests for model fallbacks or error handling in different scenarios?

Looking at the 'Known gaps' section, it lists Live network providers (Gemini, etc.) as not automated. So maybe there's a lack of automated tests for those services. Also, long-running soak tests aren't covered, which could lead to performance issues.

Documentation gaps: The manual checks include GUI elements, but if there's no detailed documentation on expected UI behavior, that's a problem. Also, the 'make_dist.sh' and installer steps might not have detailed documentation on how to use them or what to expect.

Security-wise, the 'Key storage / paths' tests cover some aspects, but what about secure deletion of keys or handling of key rotation?

In the 'Feature × automated coverage' table, mobile chat is covered by Mobile suite and `--mobile-test`, but maybe there's a lack of tests for mobile-specific features like push notifications or offline functionality?

Another thought: the 'Dispatcher' layer includes tests for routing, quota, etc., but are there tests for handling high concurrency or load testing scenarios?

Also, the 'L4 Swift selftests' include UI state, research, skills, etc., but what about testing accessibility features or localization?

In terms of documentation gaps, the 'Evidence' section mentions attaching the Markdown report to the release review, but are there instructions on how to interpret the report or what to look for?

So, compiling all these thoughts into prioritized findings, focusing on the most critical areas first.

