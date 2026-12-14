# I made the Ghost SES updater public

**TL;DR:** Ghost didn’t accept my SES PR, so I ended up writing a patch that I apply with each Ghost update. I wrote up the background here and published the updater on GitHub.

I built this after Mailgun stopped being a workable option for my Ghost site. The public repository now contains the SES setup instructions, the Ghost patch, verification checks, and the Google Cloud updater I use to create a replacement VM, update Ghost, apply the patch, and cut over safely.

I used the public repository for the Ghost 6.84.0 production update. It is designed to be adapted for other hosting providers, although the traditional-hosting path has not been tested on every provider.

Background: [my original Ghost/SES post](https://danielraffel.me/2025/11/06/i-got-ghosted-by-mailgun-so-i-built-a-fix/)

Updater: [github.com/danielraffel/ghost-ses-updater](https://github.com/danielraffel/ghost-ses-updater)
