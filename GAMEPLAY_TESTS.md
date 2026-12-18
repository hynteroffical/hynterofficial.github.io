# HYNTER Alpha 0.6 – Gameplay validation

Frontend changes are backwards-compatible with the existing five game modes. The SQL in alpha06_playable_rounds.sql must be applied and checked in the HYNTER Supabase project before Team Hunt is exposed. No account or game records are deleted.

## Manual smoke test (two phones, same safe location)
1. Sign in or use the guest flow on each device. Host creates a lobby, selects a safely walkable field, mode, time, head-start, radius and visibility. Other player joins via code. Both players mark ready.
2. Start the match. Both accept GPS permission. Verify the shared clock and role. Test foreground re-entry and GPS stop. The web app does not guarantee tracking while the screen is locked.
3. Classic: after the head start, get within radius, request catch, accept on the runner phone. Check the result and host's new-round button. Repeat Infection and Manhunt.
4. CTF: choose bases at least 60 m apart; collect flag at opposing base, then return to own base for a point. BR: verify the shrinking zone, timer, warnings and elimination. Team Hunt (only after SQL migration): let opposing players confirm catches; verify team result.
5. With power-ups enabled, collect nearby compatible power-ups, use and verify timer/effect; not every concept in the catalogue is implemented. Test disconnected device recovery and repeated rounds. Verify no location remains visible after explicitly stopping GPS or finishing a round.

SQL migration pending server-side approval. Frontend source JavaScript syntax was checked; physical GPS and multi-device end-to-end testing remain required.
