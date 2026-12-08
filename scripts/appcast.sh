# shellcheck shell=bash
# Helpers for scripts/release.sh, sourced by it (and by scripts/tests/release-test.sh, which tests them alone):
# the build-number check and the Sparkle appcast writer. Nothing here signs or reads a key.

# The download URL of a release's zip on GitHub, for a short version such as 0.2.0.
appcast_download_url() {
  printf 'https://github.com/mateuszgorecki/corn-control/releases/download/v%s/CornControl.zip\n' "$1"
}

# is_build_number VALUE: true when VALUE is a positive integer without a leading zero. Sparkle compares
# CFBundleVersion, so every release's build number is an integer greater than the last one.
is_build_number() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

# xml_escape TEXT: TEXT with &, <, >, " and ' escaped for XML text and attribute values.
xml_escape() {
  # sed, not ${s//…}: in bash 5.2 an & in the replacement stands for the match.
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\\&apos;/g"
}

# write_appcast FILE BUILD SHORT_VERSION URL LENGTH SIGNATURE [PUB_DATE]: writes an appcast with one item for
# Sparkle. BUILD is CFBundleVersion (an integer), SHORT_VERSION CFBundleShortVersionString, LENGTH the zip's size
# in bytes and SIGNATURE its EdDSA signature from `sign_update -p`. PUB_DATE defaults to now (RFC 822, UTC).
write_appcast() {
  local file="$1" build="$2" short="$3" url="$4" length="$5" signature="$6"
  local date="${7:-$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')}"
  is_build_number "$build" || { echo "appcast: build number \"$build\" isn't an integer" >&2; return 1; }
  [[ "$length" =~ ^[0-9]+$ ]] || { echo "appcast: length \"$length\" isn't a number of bytes" >&2; return 1; }
  [[ -n "$short" && -n "$url" && -n "$signature" ]] || { echo "appcast: version, URL and signature are required" >&2; return 1; }
  cat >"$file" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>CornControl</title>
    <link>https://github.com/mateuszgorecki/corn-control</link>
    <item>
      <title>CornControl $(xml_escape "$short")</title>
      <pubDate>$(xml_escape "$date")</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$(xml_escape "$short")</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="$(xml_escape "$url")" length="$length" type="application/octet-stream" sparkle:edSignature="$(xml_escape "$signature")"/>
    </item>
  </channel>
</rss>
XML
}
