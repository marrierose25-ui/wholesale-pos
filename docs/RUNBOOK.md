# Keeping it running

For the person who owns the code and the server. The shop needs none of this
and knows nothing about a server; its own help is in
[USER_GUIDE.md](USER_GUIDE.md).

## What runs by itself

| What | How you notice that it stopped |
| --- | --- |
| Selling without internet | never needs the server |
| Sync | Settings > Cloud Sync on the device |
| The daily Google Drive backup | the owner gets a message |
| License renewal (`docs/LICENSING.md`) | the device warns 30 days before the end |
| Check the numbers, once a day | the owner gets a message and sends you a picture |
| Three random shops every night (`whole-shop.yml`) | GitHub sends an e-mail about a failed run |

## What you do

| When | What |
| --- | --- |
| Every month | Supabase dashboard: the project is active, the database is well under its limit (500 MB on the free plan). Ask the shop if the last Drive backup is from today. |
| Every 3 months | Restore the newest backup on a computer that is not the shop's and press **Check the numbers**. Save a copy of the server's database outside Supabase. |
| Every 50 days | If nothing was pushed: look at the nightly run in GitHub and turn it on again when it stopped. GitHub stops it in a public repository after 60 days without activity. In a private one it uses the plan's minutes. |
| Before each new version | `docs/DEVELOPMENT.md`, "Before a change is done". Server first, apps after it. |
| Every year | Domain, Google client, Android developer account and Supabase are still yours, paid, and have a working e-mail. |

**Keep two copies, in two places, of what nobody can make again:** the license
seed, the Android keystore with its passwords, `drive_client.json`, and the
passwords of Supabase, Google, GitHub and Cloudflare.

## When something breaks

| What you hear | Do this |
| --- | --- |
| "It does not sync", on every device | Supabase dashboard. A paused project: press Restore. Free projects are paused after a week with little use, and can be restored for one year. Devices keep selling and send everything after. |
| "It does not sync", on one device | Settings > Cloud Sync there: the reason is on the page. |
| "Some numbers are wrong" | The picture names the sale or item. Compare it on two devices and on the web. Repeat it in a test before you change anything; never correct the live database by hand first. |
| A phone refuses to install the app | Android asks for a registered developer (Google brings this to all countries from 2027). Register the app and its signing key in the Android Developer Console. |
| A device is lost | The owner: Settings > My devices > Deactivate. |
| The server is gone | A new project (`docs/DEVELOPMENT.md`, "Server") has a new address, so build new apps. Put the newest database copy into it. |
| A new version is bad | Publish the version before it again. The database files only add, so older apps keep working. Never install an older app over a newer **device** database: it is refused. |

## Known limits

- **Change a carton size only while every device is online and synced.** Work
  done offline keeps the size it was made with, so its stock is right, but the
  person saw the old number of pieces.
- A Warehouse line above about 2.1 million of the smallest unit rounds a part
  of a piece up.
- Amounts have at most three digits after the point.
- The same goods sold offline on two devices can be more than there are: both
  sales stay and the owner is asked to count.
- **Restore Data** needs a new activation and new passwords for the workers.
- **Check the numbers** finds what contradicts itself. It can not know that the
  wrong item or a wrong price was typed.
- No test covers every possible situation. The random shops make new ones every
  night, and that is why they must keep running.
