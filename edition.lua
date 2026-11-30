-- edition.lua
-- What this package allows. Edit THIS file to ship an addon that never goes online (for example
-- the copy submitted to a private server that allows no web traffic):
--
--   webSync = false  -> the addon never contacts the LSManager server. Its web code is not even
--                      loaded. /lsm now saves each capture to a file in the attendance folder
--                      (/lsm folder); LSM Sync uploads them, or members import them on the app's
--                      Game Addon page.
--
-- With webSync = true, a super admin can still switch Web Sync off for every connected addon from
-- the website's Admin tab; this file decides only what the package itself allows.
return {
    webSync = true,
}
