---
sidebar: false
---

# Apps

These apps speak Open Watch Party, so their users can watch together in one room. One person creates a room and shares its code, and the others join from any app on this list. Each person plays their own copy of the title, from wherever their app plays it.

| App | Plays from | Runs on |
|---|---|---|
| [Plezy](https://plezy.app) | Plex, Jellyfin, Emby | iPhone, iPad, Apple TV, Mac, Android, Android TV, Fire TV, Windows, Linux |
| [Tortuga](https://usetortuga.app) | Stremio addons | iPhone, iPad, Apple TV, Mac, Android, Android TV, Windows, Linux |
| [Liquiflux](https://github.com/Foehammer1987/Liquiflux) | Plex | Android, Android TV, Fire TV, Windows |
| [Plaivo](https://plaivo.app) | Plex, Jellyfin | Mac, Windows |
| [Płyń](https://plyn.tv/) | Plex | LG TVs, in nightly builds |
| [Rivulet](https://github.com/l984-451/Rivulet) | Plex, Jellyfin, Emby | iPhone, iPad, Apple TV |

## Add your app

To add an app, open a pull request that adds its row to the table above. An app belongs on the list when all of these hold:

- People can install a build of it that includes Open Watch Party.
- It uses the public relays under the [terms of use](../../docs/terms.md#who-may-use-the-public-relay), so it is open source or has written permission.
- It sends its own name as its `client` name, as the [terms](../../docs/terms.md#the-client-name) require.
