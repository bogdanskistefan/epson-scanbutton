#!/bin/bash
# Pre-Consume-Skript für Paperless-ngx: entfernt leere Seiten aus Scans des Daemons.
#
# Vorlage: Paperless-ngx-Wiki, „Pre-Consume Script Examples" -> „Removing Blank Pages"
# (Ghostscript + qpdf). Abweichung: entschieden wird nicht nach der Tinten-
# deckung (ink_cov), sondern nach dem Anteil wirklich dunkler Pixel. ink_cov
# zählt den Papierton mit: Bei Graustufen-Scans (FF-680W) kam eine leere Seite
# so auf ~13 % K, Textseiten auf ~15 % — nicht trennbar.
#
# Verfahren: jede Seite mit Ghostscript als Graustufenbild (75 dpi) rendern,
# Rand (links/rechts 8 %, oben/unten 5 %) weglassen — dort liegen Lochungen,
# Kantenschatten und Einzugsspuren —, dann den Anteil der Pixel messen, die
# deutlich dunkler als der Papierton sind (< 60 % des Medians). Gemessen am
# FF-680W: leere Seite 0,000 %, Textseiten 2,5–4,7 %.
#
# Einbinden: PAPERLESS_PRE_CONSUME_SCRIPT=/pfad/zu/remove-blank-pages.sh
# Schwelle anpassbar über BLANK_PAGE_MAX_DARK (Prozent dunkler Pixel, Standard 0.1).
# Benötigt gs, qpdf, pdfinfo, file und python3 (alle im Paperless-ngx-Image).
#
# Schutzregeln:
# - nur Dateien des Daemons (scan_*.pdf), alles andere bleibt unangetastet;
# - nie alle Seiten entfernen;
# - nur DOCUMENT_WORKING_PATH ändern (siehe Paperless-Doku zu Pre-Consume-Skripten).
set -euo pipefail
export LC_ALL=C

IN="${DOCUMENT_WORKING_PATH:?DOCUMENT_WORKING_PATH fehlt}"
NAME="$(basename "${DOCUMENT_SOURCE_PATH:-$IN}")"
MAX_DARK="${BLANK_PAGE_MAX_DARK:-0.1}"

case "$NAME" in
  scan_*.pdf) ;;
  *) exit 0 ;;
esac

TYPE="$(file -b "$IN")"
if [ "${TYPE%%,*}" != "PDF document" ]; then
  echo "remove-blank-pages: $NAME übersprungen (kein PDF: $TYPE)"
  exit 0
fi

PAGES="$(pdfinfo "$IN" | awk '/^Pages:/ {print $2}')"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

gs -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=pgmraw -r75 -o "$TMP/p-%04d.pgm" "$IN"

KEEP="$(python3 - "$MAX_DARK" "$NAME" "$TMP"/p-*.pgm <<'PY'
import sys

max_dark, name, files = float(sys.argv[1]), sys.argv[2], sys.argv[3:]


def read_pgm(path):
    with open(path, "rb") as f:
        data = f.read()
    fields, pos = [], 0
    while len(fields) < 4:          # P5, Breite, Höhe, Maxwert; Kommentare überspringen
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            pos = data.index(b"\n", pos) + 1
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    if fields[0] != b"P5" or int(fields[3]) > 255:
        raise SystemExit(f"{path}: kein 8-bit-PGM")
    w, h = int(fields[1]), int(fields[2])
    return w, h, data[pos + 1:pos + 1 + w * h]


keep = []
for n, path in enumerate(files, 1):
    w, h, px = read_pgm(path)
    x0, x1 = int(w * 0.08), int(w * 0.92)
    y0, y1 = int(h * 0.05), int(h * 0.95)
    inner = b"".join(px[y * w + x0:y * w + x1] for y in range(y0, y1))
    hist = [0] * 256
    for v in inner:
        hist[v] += 1
    total, acc, median = len(inner), 0, 255
    for v, c in enumerate(hist):
        acc += c
        if acc * 2 >= total:
            median = v
            break
    limit = int(median * 0.6)
    dark = 100 * sum(hist[:limit]) / total if total else 0.0
    is_kept = dark > max_dark
    print(f"remove-blank-pages: {name} Seite {n} dunkel={dark:.3f}% "
          f"(Papier {median}) {'behalten' if is_kept else 'leer, entfernt'}",
          file=sys.stderr)
    if is_kept:
        keep.append(str(n))
print(",".join(keep))
PY
)"

if [ -z "$KEEP" ]; then
  echo "remove-blank-pages: $NAME alle $PAGES Seiten leer — unverändert gelassen"
  exit 0
fi
if [ "$(echo "$KEEP" | tr ',' '\n' | wc -l)" -eq "$PAGES" ]; then
  exit 0
fi

qpdf "$IN" --warning-exit-0 --replace-input --pages . "$KEEP" --
echo "remove-blank-pages: $NAME behalten: Seiten $KEEP von $PAGES"
