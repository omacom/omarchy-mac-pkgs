#!/bin/bash

# The encrypt install hook appends the Mac's Plymouth addendum to the initramfs
# copy of the Omarchy theme, never the installed theme. test/integration checks
# the addendum against the runtime's theme.

set -euo pipefail

# shellcheck source=base-test.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

INSTALL=$ROOT/files/usr/lib/initcpio/install/omarchy-mac-encrypt
ADDENDUM=$ROOT/files/usr/lib/omarchy/initcpio/omarchy-mac-plymouth.script

[[ -f $ADDENDUM ]] || fail "the Plymouth addendum is in the package files tree"
require_command node

ADDENDUM="$ADDENDUM" node <<'JS'
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

// Translate Plymouth script syntax to JS, preserving Plymouth's string lexer
// (script-scan.c decodes only \n, \e, \0, \" and passes \x through as literal x)
// and function-local variable scoping.
function transpilePlymouth(source) {
  let out = "";
  let i = 0;
  while (i < source.length) {
    const ch = source[i];
    if (ch === '"') {
      let decoded = "";
      i++;
      while (i < source.length && source[i] !== '"') {
        if (source[i] === "\\") {
          i++;
          const esc = source[i];
          if (esc === "n") decoded += "\n";
          else if (esc === "e") decoded += "\x1b";
          else if (esc === "0") decoded += "\0";
          else if (esc === '"') decoded += '"';
          else decoded += esc;
        } else {
          decoded += source[i];
        }
        i++;
      }
      assert.equal(source[i], '"', "unterminated string literal in Plymouth script");
      out += JSON.stringify(decoded);
      i++;
      continue;
    }
    if (ch === "#") {
      while (i < source.length && source[i] !== "\n") i++;
      if (i < source.length) {
        out += "\n";
        i++;
      }
      continue;
    }
    out += ch;
    i++;
  }

  out = out.replace(/\bfun\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/g, "function $1(");
  out = out.replace(/\bNULL\b/g, "null");

  // In Plymouth script, unqualified assignments inside a function are local.
  let result = "";
  let pos = 0;
  const fnRe = /\bfunction\s+[A-Za-z_][A-Za-z0-9_]*\s*\(([^)]*)\)\s*\{/g;
  let match;
  while ((match = fnRe.exec(out)) !== null) {
    result += out.slice(pos, match.index);
    const params = new Set(
      match[1]
        .split(",")
        .map((p) => p.trim())
        .filter(Boolean)
    );
    const bodyStart = fnRe.lastIndex;
    let depth = 1;
    let j = bodyStart;
    let str = false;
    let esc = false;
    while (j < out.length && depth > 0) {
      const c = out[j];
      if (str) {
        if (esc) esc = false;
        else if (c === "\\") esc = true;
        else if (c === '"') str = false;
      } else if (c === '"') {
        str = true;
      } else if (c === "{") {
        depth++;
      } else if (c === "}") {
        depth--;
      }
      j++;
    }
    const body = out.slice(bodyStart, j - 1);
    const stripped = body.replace(/"(?:\\.|[^"\\])*"/g, '""');
    const locals = new Set();
    const assignRe = /(^|[^.\w$])([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)/g;
    let am;
    while ((am = assignRe.exec(stripped)) !== null) {
      const name = am[2];
      if (!params.has(name) && name !== "global") locals.add(name);
    }
    const decl = locals.size > 0 ? `var ${[...locals].join(", ")};\n` : "";
    result += out.slice(match.index, bodyStart) + decl + body + "}";
    pos = j;
    fnRe.lastIndex = j;
  }
  result += out.slice(pos);
  return result;
}

const scriptSource = fs.readFileSync(process.env.ADDENDUM, "utf8");
const jsSource = transpilePlymouth(scriptSource);

// Font metrics matching Plymouth label-freetype at 96 DPI (scale_factor = 1).
const FONT_METRICS = {
  "Sans 12": { charWidth: 8, lineHeight: 16 },
  "Sans 16": { charWidth: 11, lineHeight: 22 },
  "Sans 24": { charWidth: 16, lineHeight: 32 },
  "Sans 28": { charWidth: 19, lineHeight: 37 },
};

function makeImage(width, height, meta = {}) {
  return {
    _width: width,
    _height: height,
    _meta: meta,
    GetWidth() { return this._width; },
    GetHeight() { return this._height; },
    Scale(w, h) {
      return makeImage(Math.trunc(w), Math.trunc(h), {
        ...this._meta,
        scaled: true,
        unscaledWidth: this._width,
        unscaledHeight: this._height,
      });
    },
  };
}

let displays = [{ width: 2408, height: 1506 }];
const callbacks = {};
const calls = [];
let textRenderCalls = 0;
const globalState = { max_progress: 0.4 };

const logo = {
  image: makeImage(800, 188),
  y: 0,
  sprite: {
    GetY() { return logo.y; },
  },
};
const entry = {
  image: makeImage(286, 48),
  y: 0,
};
const progress_box = {
  image: makeImage(300, 10),
  y: 0,
};
const progress_bar = {
  original_image: makeImage(300, 10),
  image: null,
  sprite: { SetImage(img) { progress_bar.lastImage = img; } },
};
const message_sprite = {
  image: null,
  opacity: 0,
  x: 10,
  y: 10,
  z: 10000,
  SetImage(img) { this.image = img; },
  SetOpacity(op) { this.opacity = op; },
  SetPosition(x, y, z) {
    calls.push("SetPosition");
    this.x = x;
    this.y = y;
    this.z = z;
  },
};

function updateThemeLayout() {
  const maxHeight = displays.reduce((m, d) => Math.max(m, d.height), 0);
  // Mirrors packaged omarchy.script: logo 188px, gap 40px, entry 48px, bar 10px.
  logo.y = maxHeight / 2 - logo.image.GetHeight() / 2;
  entry.y = logo.y + logo.image.GetHeight() + 40;
  progress_box.y = entry.y + entry.image.GetHeight() / 2 - progress_box.image.GetHeight() / 2;
}
updateThemeLayout();

// Plymouth String() operates on raw UTF-8 bytes (script-lib-string.c).
function PlymouthString(text) {
  const buf = Buffer.from(String(text), "utf8");
  return {
    Length() { return buf.length; },
    CharAt(index) {
      if (index < 0 || index >= buf.length) return "";
      return String.fromCharCode(buf[index]);
    },
    SubString(start, end) {
      if (start < 0 || end < start) return null;
      if (start >= buf.length) return "";
      return buf.subarray(start, Math.min(end, buf.length)).toString("utf8");
    },
  };
}

const sandbox = {
  global: globalState,
  logo,
  progress_box,
  progress_bar,
  message_sprite,
  Math: { Int: (v) => Math.trunc(v) },
  String: PlymouthString,
  Window: {
    GetWidth(i) {
      if (i !== undefined) return i >= 0 && i < displays.length ? displays[i].width : null;
      return displays.reduce((m, d) => Math.max(m, d.width), 0);
    },
    GetHeight(i) {
      if (i !== undefined) return i >= 0 && i < displays.length ? displays[i].height : null;
      return displays.reduce((m, d) => Math.max(m, d.height), 0);
    },
  },
  Image: {
    Text(text, r, g, b, a, font, align) {
      textRenderCalls++;
      assert.equal(a, 1, "Image.Text passes explicit alpha 1");
      assert.equal(align, "center", "Image.Text uses centered alignment");
      const metrics = FONT_METRICS[font];
      assert.ok(metrics, `unexpected font requested: ${font}`);
      const str = String(text);
      assert.ok(!str.includes("\uFFFD"), `UTF-8 sequence split in rendered text: ${str}`);
      if (str.length === 0) return makeImage(0, 0, { font, text: str, lines: [] });
      const lines = str.split("\n");
      const maxChars = lines.reduce((m, l) => Math.max(m, [...l].length), 0);
      return makeImage(maxChars * metrics.charWidth, lines.length * metrics.lineHeight, {
        font,
        text: str,
        lines,
        lineHeight: metrics.lineHeight,
        scaled: false,
      });
    },
  },
  Plymouth: {
    SetSystemUpdateFunction(fn) { callbacks.systemUpdate = fn; },
    SetDisplayNormalFunction(fn) { callbacks.displayNormal = fn; },
    SetBootProgressFunction(fn) { callbacks.bootProgress = fn; },
    SetDisplayMessageFunction(fn) { callbacks.displayMessage = fn; },
    SetHideMessageFunction(fn) { callbacks.hideMessage = fn; },
    SetRefreshFunction(fn) { callbacks.refresh = fn; },
  },
  stop_fake_progress() { calls.push("stop_fake_progress"); },
  hide_password_dialog() { calls.push("hide_password_dialog"); },
  show_progress_bar() { calls.push("show_progress_bar"); },
  update_progress_bar(fraction) { calls.push(`update_progress_bar:${fraction}`); },
  display_normal_callback() { calls.push("display_normal_callback"); },
  progress_callback(d, p) { calls.push(`progress_callback:${d}:${p}`); },
  refresh_callback() {
    calls.push("refresh_callback");
    updateThemeLayout();
  },
};

vm.runInNewContext(jsSource, sandbox);

// 1. All required Plymouth hooks are registered.
for (const key of ["systemUpdate", "displayNormal", "bootProgress", "displayMessage", "hideMessage", "refresh"]) {
  assert.equal(typeof callbacks[key], "function", `callback ${key} is registered`);
}

// 2. System-update owns the progress bar and blocks boot-progress/normal takeover.
calls.length = 0;
callbacks.systemUpdate(50);
assert.ok(calls.includes("stop_fake_progress"));
assert.ok(calls.includes("hide_password_dialog"));
assert.ok(calls.includes("show_progress_bar"));
assert.ok(calls.includes("update_progress_bar:0.5"));
assert.equal(globalState.max_progress, 0);

calls.length = 0;
callbacks.bootProgress(1.0, 0.8);
assert.equal(calls.length, 0, "boot progress is ignored during system-update");
callbacks.displayNormal();
assert.deepEqual(calls, ["hide_password_dialog", "show_progress_bar"]);

// 3. Font scales up cleanly with display width (catches reversed thresholds).
const heights = [];
for (const [width, height, expectedFont] of [
  [1920, 1080, "Sans 16"],
  [2408, 1506, "Sans 24"],
  [3024, 1964, "Sans 24"],
  [3456, 2234, "Sans 28"],
]) {
  displays = [{ width, height }];
  updateThemeLayout();
  callbacks.displayMessage("Encrypting your drive...");
  assert.equal(message_sprite.opacity, 1);
  assert.equal(message_sprite.image._meta.font, expectedFont, `width ${width} uses ${expectedFont}`);
  assert.equal(message_sprite.image._meta.scaled, false);
  assert.equal(message_sprite.x, width / 2 - message_sprite.image.GetWidth() / 2);
  assert.equal(message_sprite.y, progress_box.y + progress_box.image.GetHeight() + 28);
  heights.push(message_sprite.image.GetHeight());
}
assert.ok(heights[0] < heights[1] && heights[1] === heights[2] && heights[2] < heights[3],
  `expected strictly increasing font heights across tiers, got ${heights}`);

// 4. Long encryption diagnostic wraps in O(log n) calls and preserves interior spaces verbatim.
displays = [{ width: 1024, height: 768 }];
updateThemeLayout();
const longDiag =
  "Omarchy could not encrypt this Mac: install.conf is malformed: " +
  "wrong  value without equals sign while validating /boot/efi/omarchy/install.conf " +
  "for partition /dev/disk/by-partuuid/12345678-90ab-cdef-1234-567890abcdef";
textRenderCalls = 0;
callbacks.displayMessage(longDiag);
assert.equal(message_sprite.opacity, 1);
assert.ok(message_sprite.image.GetWidth() <= 1024 - 80, "wrapped diagnostic fits within 1024-wide margins");
assert.ok(message_sprite.image._meta.lines.length >= 3, "long diagnostic wraps onto multiple lines");
assert.equal(message_sprite.image._meta.scaled, false, "wrapped diagnostic stays unscaled and readable");
assert.ok(message_sprite.image._meta.lineHeight >= 16, "per-line height remains readable");
assert.ok(message_sprite.image._meta.text.includes("wrong  value"),
  "wrapping preserves consecutive interior spaces verbatim");
assert.equal(message_sprite.image._meta.lines.join(" "), longDiag,
  "wrapping preserves every character and space of the diagnostic verbatim");

// Many short words also wrap in O(log n) Image.Text calls (not one render per word).
const manyShortWords = "Omarchy could not encrypt this Mac: " + "a b c d ".repeat(26).trim();
textRenderCalls = 0;
callbacks.displayMessage(manyShortWords);
assert.ok(message_sprite.image.GetWidth() <= 1024 - 80);
assert.equal(message_sprite.image._meta.lines.join(" "), manyShortWords);
assert.ok(textRenderCalls <= 35,
  `expected O(log n) Image.Text calls for many-short-words diagnostic, got ${textRenderCalls}`);

// 5. Long unbroken 200-byte ASCII token splits in O(log n) Image.Text calls and leaves no blank line before \n.
textRenderCalls = 0;
const longUnbroken = "W".repeat(200);
callbacks.displayMessage(longUnbroken);
assert.ok(message_sprite.image.GetWidth() <= 1024 - 80, "200-byte token fits within margins");
assert.equal(message_sprite.image._meta.lines.join(""), longUnbroken, "200-byte token is preserved verbatim");
assert.equal(message_sprite.image._meta.scaled, false, "200-byte token wraps instead of shrinking");
assert.ok(textRenderCalls <= 35, `expected O(log n) Image.Text calls for 200-byte token, got ${textRenderCalls}`);

const splitThenNewline = "A".repeat(140) + "\nRECOVERY";
callbacks.displayMessage(splitThenNewline);
assert.ok(!message_sprite.image._meta.lines.includes(""),
  `explicit newline after a split token must not add a blank line: ${JSON.stringify(message_sprite.image._meta.lines)}`);
assert.equal(message_sprite.image._meta.lines.at(-1), "RECOVERY");

// 6. Multi-byte UTF-8 tokens (both mixed and pure adjacent non-ASCII) wrap cleanly without scaling.
const longUtf8Mixed =
  "Error: café /dev/disk/by-partuuid/" + "a1b2c3d4-".repeat(16) + "résumé.conf";
callbacks.displayMessage(longUtf8Mixed);
assert.ok(message_sprite.image.GetWidth() <= 1024 - 80, "mixed UTF-8 path fits within margins");
assert.ok(message_sprite.image._meta.lines.length >= 2, "mixed UTF-8 path wraps across lines");
assert.equal(message_sprite.image._meta.scaled, false);

const pureCyrillic = "Ж".repeat(120);
callbacks.displayMessage(pureCyrillic);
assert.ok(message_sprite.image.GetWidth() <= 1024 - 80, "120-char Cyrillic token fits within margins");
assert.ok(message_sprite.image._meta.lines.length >= 2, "adjacent non-ASCII characters wrap at codepoint boundaries");
assert.equal(message_sprite.image._meta.lines.join(""), pureCyrillic, "Cyrillic token preserved verbatim");
assert.equal(message_sprite.image._meta.scaled, false, "Cyrillic token wraps instead of bitmap-scaling");

// 7. Narrower second display triggers re-render on refresh and keeps edges inside both screens.
displays = [{ width: 2560, height: 1600 }];
updateThemeLayout();
const mediumDiag =
  "Omarchy could not encrypt this Mac: could not verify /boot/omarchy/encrypt.state before resuming";
callbacks.displayMessage(mediumDiag);
assert.equal(message_sprite.image._meta.font, "Sans 24");
const wideWidth = message_sprite.image.GetWidth();
assert.ok(wideWidth > 1200, "diagnostic exceeds 1280px display width before second screen connects");

displays = [{ width: 2560, height: 1600 }, { width: 1280, height: 720 }];
calls.length = 0;
callbacks.refresh();
const refreshIdx = calls.indexOf("refresh_callback");
const placeIdx = calls.indexOf("SetPosition");
assert.ok(refreshIdx >= 0, "refresh invokes the upstream refresh_callback");
assert.ok(placeIdx > refreshIdx, "refresh lets the theme lay out first, then places the message");
assert.equal(message_sprite.image._meta.font, "Sans 16", "narrower display lowers font tier");
assert.ok(message_sprite.image.GetWidth() <= 1280 - 80, "message fits inside narrower display");
const leftEdge = message_sprite.x;
const rightEdge = message_sprite.x + message_sprite.image.GetWidth();
const smallDisplayLeft = (2560 - 1280) / 2;
const smallDisplayRight = smallDisplayLeft + 1280;
assert.ok(leftEdge >= smallDisplayLeft && rightEdge <= smallDisplayRight,
  `message [${leftEdge}, ${rightEdge}] must lie within smaller display [${smallDisplayLeft}, ${smallDisplayRight}]`);

// 8. Very tall diagnostic on 720p steps down font, and ultra-short 360px display uses the free band above the logo.
displays = [{ width: 1280, height: 720 }];
updateThemeLayout();
const veryLongDiag = ("disk encryption verification failed for volume entry ").repeat(18).trim();
callbacks.displayMessage(veryLongDiag);
assert.ok(message_sprite.y + message_sprite.image.GetHeight() <= 720 - 24,
  "tall wrapped diagnostic stays above bottom edge of 720p display");
assert.equal(message_sprite.image._meta.font, "Sans 12", "tall diagnostic steps down font before scaling");

displays = [{ width: 1280, height: 360 }];
updateThemeLayout();
callbacks.displayMessage("Disk error");
const msgTop = message_sprite.y;
const msgBottom = msgTop + message_sprite.image.GetHeight();
assert.ok(msgTop >= 0 && msgBottom <= 360,
  `message on 360px-tall display must stay visible: [${msgTop}, ${msgBottom}]`);
assert.ok(msgBottom <= logo.y,
  `message [${msgTop}, ${msgBottom}] must sit in the free band above logo [${logo.y}, ${logo.y + logo.image.GetHeight()}], clear of entry [${entry.y}, ${entry.y + entry.image.GetHeight()}] and bar`);

// On 960x540 (lower band ~55px, upper band ~160px), a multi-line diagnostic moves above the logo unscaled.
displays = [{ width: 960, height: 540 }];
updateThemeLayout();
const eightLineDiag = Array.from({ length: 8 }, (_, n) => `line ${n + 1} diagnostic`).join("\n");
callbacks.displayMessage(eightLineDiag);
assert.equal(message_sprite.image._meta.scaled, false,
  "multi-line diagnostic on 960x540 uses the taller upper band unscaled instead of shrinking into the 55px lower band");
assert.ok(message_sprite.y >= 0 && message_sprite.y + message_sprite.image.GetHeight() <= logo.y,
  "multi-line diagnostic on 960x540 sits cleanly above the logo");

// 9. Late-arriving display re-renders message once display attaches.
displays = [];
updateThemeLayout();
callbacks.displayMessage("Preparing your Mac...");
displays = [{ width: 2408, height: 1506 }];
callbacks.refresh();
assert.equal(message_sprite.opacity, 1);
assert.equal(message_sprite.image._meta.font, "Sans 24");
assert.equal(message_sprite.x, 2408 / 2 - message_sprite.image.GetWidth() / 2);
assert.equal(message_sprite.y, progress_box.y + progress_box.image.GetHeight() + 28);

// 10. Hide requires exact match (empty-string hide does not erase a newer error) and survives resize.
callbacks.displayMessage("");
assert.equal(message_sprite.opacity, 0);
callbacks.displayMessage("Disk error");
assert.equal(message_sprite.opacity, 1);
callbacks.hideMessage("");
assert.equal(message_sprite.opacity, 1, "hiding an earlier empty message must not erase a newer error");
callbacks.hideMessage("Encrypting your drive...");
assert.equal(message_sprite.opacity, 1, "hiding a stale message must not erase the active error");
callbacks.hideMessage("Disk error");
assert.equal(message_sprite.opacity, 0, "matching hide clears the active message");

displays = [{ width: 3456, height: 2234 }];
callbacks.refresh();
assert.equal(message_sprite.opacity, 0, "a resize after hide must not resurrect a hidden message");
JS
pass "the addendum drives the bar, scales/wraps messages for multi-display Retina screens, and honours exact hides"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Pass the staged addendum as a quoted variable, with a space in its filename
# even when the checkout path has none. Stub mkinitcpio's add_* helpers below.
test_addendum="$tmp/plymouth addendum.script"
cp "$ADDENDUM" "$test_addendum"
sed 's|/usr/lib/omarchy/initcpio/omarchy-mac-plymouth.script|"$TEST_PLYMOUTH_ADDENDUM"|' "$INSTALL" >"$tmp/hook"

run_build() {
  TEST_PLYMOUTH_ADDENDUM="$test_addendum" BUILDROOT=$1 bash -c '
    add_module() { :; }
    add_all_modules() { :; }
    add_binary() { :; }
    add_file() { :; }
    add_symlink() { :; }
    source "$1"
    build
  ' bash "$tmp/hook"
}

theme_dir=usr/share/plymouth/themes/omarchy
mkdir -p "$tmp/installed" "$tmp/root/$theme_dir"
printf '# Omarchy theme\nfun progress_callback(duration, progress) {}\n' >"$tmp/installed/omarchy.script"
cp "$tmp/installed/omarchy.script" "$tmp/original"
# mkinitcpio may hardlink or reflink what it copies: the installed file must survive.
ln "$tmp/installed/omarchy.script" "$tmp/root/$theme_dir/omarchy.script"
run_build "$tmp/root" || fail "the install hook builds with the theme in the image"
cmp -s "$tmp/installed/omarchy.script" "$tmp/original" || fail "the installed theme is left as it was"
cat "$tmp/original" "$ADDENDUM" >"$tmp/expected"
cmp -s "$tmp/root/$theme_dir/omarchy.script" "$tmp/expected" ||
  fail "the image's theme is the installed theme followed by the addendum" "$(diff "$tmp/expected" "$tmp/root/$theme_dir/omarchy.script" || true)"
[[ ! -e $tmp/root/$theme_dir/omarchy.script.mac ]] || fail "no temporary file is left in the image"
pass "the image gets the theme plus the addendum, and the installed theme is untouched"

mkdir -p "$tmp/bare"
run_build "$tmp/bare" || fail "the install hook builds without a Plymouth theme"
[[ -z $(find "$tmp/bare" -mindepth 1 -print -quit) ]] || fail "without the Omarchy theme nothing is added"
pass "an image without the Omarchy theme gets no addendum"
