# TIDAL Plugin for Squeezebox

## Manual installation package

To make a ZIP for extraction into the LMS `Plugins/` directory, run:

```bash
perl tools/build-manual-zip.pl /path/to/output-directory
```

This requires Perl's `Archive::Zip` module and creates `TIDAL.zip` containing
the `TIDAL/` directory. Extracting it into `Plugins/` installs files under
`Plugins/TIDAL/`, not `Plugins/API/` or other top-level directories. This
replaces an existing installation of the TIDAL plugin; it does not install
alongside the original as a separate plugin.

LMS's plugin repository installer also accepts this `TIDAL/`-rooted layout;
the GitHub release workflow uses the same builder.

An early 1.11.1.1 test ZIP incorrectly had files at its root. If it was
extracted into `Plugins/`, it could have left an extra `Plugins/install.xml`
identifying itself as TIDAL. LMS can discover that competing manifest even
after a corrected ZIP is installed. Check its contents before removing it;
do not remove unrelated files or other plugins.

## TODO

* a lot
* use [latest API](https://developer.tidal.com/documentation/api/api-reference) once it's stable and released

## Thanks!

This implementation was inspired by the following projects:

* https://github.com/tamland/python-tidal
* https://github.com/Fokka-Engineering/libopenTIDAL
* https://tidalapi.netlify.app

## Offline regression check

Run the DASH-to-FLAC converter against synthetic fixtures without an LMS
runtime or network access:

```bash
perl tools/test-mpd-to-flac-offline.pl
perl tools/test-dash-seek.pl
perl tools/test-playback-token.pl
perl tools/test-plugin-init.pl
perl tools/test-manual-zip.pl
```

Set `TIDAL_TEST_FLAC` to an available `flac` executable to also check real
FLAC decoding to both PCM byte orders. Set `TIDAL_TEST_SOX` as well to test
24-bit/192 kHz remuxing and 48 kHz resampling. With an LMS transcoder test harness,
set `LMS_TEST_HARNESS` to its absolute path and run
`perl tools/test-dash-convert-selection.pl` to exercise LMS's rule selection.
Set `SQUEEZEDSP_NOWPLAYING` to the absolute path of SqueezeDSP's
`SqueezeDSP/NowPlaying.pm` when running `test-dash-seek.pl` to exercise the
two plugins' sample-information hooks together.
The installed SqueezeDSP hook can cycle with TIDAL; the optional integration
check will fail until the SqueezeDSP side is fixed. TIDAL exposes
`wrapsSampleInfoHook($current, $previous)` so a cooperating hook can recognize
when the current TIDAL wrapper already delegates to it.
The remaining synthetic fixtures check output structure and errors, not
playable audio.
Hi-Res seeking starts at the nearest preceding DASH segment boundary rather
than the exact requested time. LMS sends supported FLAC sample rates unchanged
and uses its Sox resampling rule when a FLAC-capable player or sync group
requires a lower rate. A 48 kHz/24-bit stream is also decoded to PCM/AIFF
without resampling when that is the supported lossless output format.
For DASH playback on older Squeezebox, Boom, Transporter and Receiver players,
including sync groups containing one, FLAC output is re-encoded with Sox at
compression level 0, matching the existing legacy-player precaution. Other
output formats are unaffected.
For CD-rate or MP3-only players, groups without a common lossless format, and
PCM/AIFF players whose rate limit is below the source, the plugin requests CD
quality. This last fallback avoids sending raw audio with an incorrect LMS
sample-rate header. TIDAL may return direct FLAC or DASH for a CD request;
DASH decoding requires LMS's `flac` binary, and MP3 output also requires
`lame`. If the returned CD stream is still unsuitable for a player, playback
fails rather than sending incorrectly labelled audio. LMS reports unavailable
conversion binaries (including `sox` when downsampling); converter failures
after playback is selected do not automatically fall back to CD quality.
The DASH conversion rules do not currently route audio through SqueezeDSP.
Only Hi-Res requests use the playback-profile token. If its refresh fails,
TIDAL uses the standard token and waits 60 seconds before retrying the refresh.
The DASH converter uses a Perl runtime, normally the server's. Windows uses the Perl
interpreter bundled with the standard LMS installer when available; Windows
Hi-Res playback has not yet been verified on a live server.