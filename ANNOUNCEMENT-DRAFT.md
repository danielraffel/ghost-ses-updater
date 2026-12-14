# Ghost SES updater is now public

Mailgun’s changes forced me to build an Amazon SES email path for Ghost. I kept the updater private while I worked through Ghost release changes, SES analytics, backups, candidate Google Cloud VMs, and safe cutovers.

That work is now available in [ghost-ses-updater](https://github.com/danielraffel/ghost-ses-updater). It includes first-time SES setup guidance, the Google Cloud replacement-VM workflow, manual patching instructions for traditional hosting, configuration templates, and post-update verification.

The SES account and event setup were created some time ago, so I have not freshly recreated every AWS resource for this release. The repository preserves the configuration path that is running successfully on my Ghost site, while leaving provider-specific choices visible for adaptation.

I used the public repository for the next Ghost update and verified the 6.84.0 production run from it. I will continue improving it from future release ports. If you host Ghost on Google Cloud and want SES email delivery, this should give you a practical starting point.
