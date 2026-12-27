#!/usr/bin/env bash
#
# gittrend.sh — righe per cartella, commit per commit, in una tabella console
#
# Uso:  ./gittrend.sh [percorso_repo] [profondità]
#   percorso_repo  default: directory corrente
#   profondità     livello delle cartelle usate come colonne (default: 1)
#                    1 → (root)  docs  sql  src
#                    2 → (root)  docs  sql/migrations  src/api  src/ui
#
# File prodotti nella radice del repo:
#   repo_line_growth_depthN.csv  la tabella (una riga per commit, una colonna
#                                per cartella, il totale in fondo), rigenerata
#                                a ogni esecuzione
#   repo_line_growth_depthN.tsv  la cache dei conteggi (commit, cartella, righe),
#                                così alle esecuzioni successive vengono
#                                analizzati solo i commit nuovi
# La tabella viene anche stampata su stdout, i messaggi vanno su stderr:
#   ./gittrend.sh ~/progetti/app > tabella.txt
#   ./gittrend.sh ~/progetti/app | less -S      # tabelle molto larghe

set -euo pipefail

REPO_PATH="${1:-.}"
DEPTH="${2:-1}"

if ! git -C "$REPO_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	echo "Errore: '$REPO_PATH' non è un repository Git valido." >&2
	exit 1
fi
if ! [[ "$DEPTH" =~ ^[1-9][0-9]*$ ]]; then
	echo "Errore: la profondità deve essere un intero positivo (ricevuto: '$DEPTH')." >&2
	exit 1
fi

REPO_ROOT=$(git -C "$REPO_PATH" rev-parse --show-toplevel)

if ! git -C "$REPO_ROOT" pull >&2; then
	echo "Attenzione: git pull non riuscito, analizzo lo stato locale." >&2
fi

if ! git -C "$REPO_ROOT" rev-parse --verify -q HEAD >/dev/null; then
	echo "Errore: il repository non ha ancora commit." >&2
	exit 1
fi

DATA_FILE="$REPO_ROOT/repo_line_growth_depth${DEPTH}.tsv"
CSV_FILE="$REPO_ROOT/repo_line_growth_depth${DEPTH}.csv"
HEADER=$'CommitHash\tCommitTimestamp\tFolder\tLines'

if [ -s "$DATA_FILE" ] && [ "$(head -n 1 "$DATA_FILE")" != "$HEADER" ]; then
	echo "Attenzione: '$DATA_FILE' ha un formato inatteso, lo ricreo da capo." >&2
	rm -f "$DATA_FILE"
fi
if [ ! -s "$DATA_FILE" ]; then
	printf '%s\n' "$HEADER" > "$DATA_FILE"
fi

# Esclusione locale (non versionata) dei file prodotti, così un `git add .`
# non li committa e non finiscono a gonfiare i conteggi di (root)
EXCLUDE_FILE=$(git -C "$REPO_ROOT" rev-parse --git-path info/exclude)
case "$EXCLUDE_FILE" in /*) ;; *) EXCLUDE_FILE="$REPO_ROOT/$EXCLUDE_FILE" ;; esac
if ! grep -qxF '/repo_line_growth_depth*' "$EXCLUDE_FILE" 2>/dev/null; then
	mkdir -p "$(dirname "$EXCLUDE_FILE")"
	printf '%s\n' '/repo_line_growth_depth*' >> "$EXCLUDE_FILE"
fi

# Albero vuoto: confrontando ogni commit con questo, `git diff --numstat`
# restituisce le righe di ciascun file e marca i file binari con "-".
EMPTY_TREE=$(git -C "$REPO_ROOT" hash-object -t tree /dev/null)

# Commit della storia attuale non ancora presenti nel file dati
todo=$(git -C "$REPO_ROOT" log --reverse --format='%H %at' \
	| awk 'NR == FNR { if (FNR > 1) seen[$1] = 1; next } !($1 in seen)' "$DATA_FILE" -)

if [ -z "$todo" ]; then n_todo=0; else n_todo=$(printf '%s\n' "$todo" | wc -l | tr -d ' '); fi

{
	echo "--------------------------------------------------------------------------------"
	echo "Repository:  $REPO_ROOT"
	echo "Tabella CSV: $CSV_FILE"
	echo "Cache:       $DATA_FILE"
	echo "Profondità:  $DEPTH"
	echo "Commit nuovi da analizzare: $n_todo"
	echo "--------------------------------------------------------------------------------"
} >&2

# ── Analisi dei commit nuovi ─────────────────────────────────────────────────
i=0
while read -r commit_hash commit_ts <&3; do
	[ -n "$commit_hash" ] || continue
	i=$((i + 1))

	# -z: percorsi senza virgolette né escape (anche con spazi, accenti, virgolette)
	rows=$(git -C "$REPO_ROOT" diff --numstat -z --no-renames \
			--no-ext-diff --no-textconv --ignore-submodules=all "$EMPTY_TREE" "$commit_hash" \
		| tr '\0' '\n' \
		| awk -F'\t' -v c="$commit_hash" -v t="$commit_ts" -v depth="$DEPTH" '
			$1 == "-" { next }                     # file binario: non conta righe
			NF < 3 { next }
			{
				path = $3
				n = split(path, part, "/")
				if (n == 1) {
					key = "(root)"                 # file nella radice del repo
				} else {
					lim = (n - 1 < depth) ? n - 1 : depth
					key = part[1]
					for (j = 2; j <= lim; j++) key = key "/" part[j]
				}
				lines[key] += $1
			}
			END {
				any = 0
				for (f in lines) { printf "%s\t%s\t%s\t%d\n", c, t, f, lines[f]; any = 1 }
				if (!any) printf "%s\t%s\t\t0\n", c, t     # commit senza file di testo
			}')

	printf '%s\n' "$rows" >> "$DATA_FILE"
	printf '\r  Analizzati %d/%d (%s)' "$i" "$n_todo" "${commit_hash:0:8}" >&2
done 3<<< "$todo"
if [ "$n_todo" -gt 0 ]; then echo >&2; fi

# ── Tabella ──────────────────────────────────────────────────────────────────
# Le righe seguono l'ordine della storia attuale: eventuali commit nel file dati
# che non esistono più (rebase, force push) vengono ignorati.
git -C "$REPO_ROOT" log --reverse --format='%H %h %at' \
| awk -v FS='\t' -v csv="$CSV_FILE.tmp" '
	# campo CSV tra virgolette solo se contiene virgole, virgolette o a capo
	function q(s) {
		if (s ~ /[",\n\r]/) { gsub(/"/, "\"\"", s); s = "\"" s "\"" }
		return s
	}
	NR == FNR {                                   # 1° input: file dati
		if (FNR == 1) next
		nr++; rc[nr] = $1; rf[nr] = $3; rv[nr] = $4
		next
	}
	{                                             # 2° input: commit in ordine
		split($0, h, " ")
		nc++; order[nc] = h[1]; abbrev[h[1]] = h[2]; ts[h[1]] = h[3]; inhist[h[1]] = 1
	}
	END {
		for (i = 1; i <= nr; i++) {
			if (!(rc[i] in inhist)) continue
			has[rc[i]] = 1
			if (rf[i] == "") continue
			val[rc[i], rf[i]] = rv[i]
			if (!(rf[i] in isfolder)) { isfolder[rf[i]] = 1; folders[++nf] = rf[i] }
		}

		# ordinamento alfabetico delle cartelle ("(root)" finisce per prima)
		for (i = 2; i <= nf; i++) {
			x = folders[i]; j = i - 1
			while (j > 0 && folders[j] "" > x "") { folders[j + 1] = folders[j]; j-- }
			folders[j + 1] = x
		}

		# larghezze delle colonne
		w[0] = length("Commit")
		for (k = 1; k <= nf; k++) w[k] = length(folders[k])
		wt = length("Totale")
		for (i = 1; i <= nc; i++) {
			c = order[i]
			if (!(c in has)) continue
			if (length(abbrev[c]) > w[0]) w[0] = length(abbrev[c])
			tot = 0
			for (k = 1; k <= nf; k++) {
				v = ((c, folders[k]) in val) ? val[c, folders[k]] + 0 : 0
				tot += v
				if (length(v "") > w[k]) w[k] = length(v "")
			}
			total[c] = tot
			if (length(tot "") > wt) wt = length(tot "")
		}

		sep = "  "
		line = sprintf("%-" w[0] "s", "Commit")
		for (k = 1; k <= nf; k++) line = line sep sprintf("%" w[k] "s", folders[k])
		line = line sep sprintf("%" wt "s", "Totale")
		print line
		dash = line; gsub(/./, "-", dash); print dash

		row = "CommitHash,CommitTimestamp"
		for (k = 1; k <= nf; k++) row = row "," q(folders[k])
		print row ",Totale" > csv

		for (i = 1; i <= nc; i++) {
			c = order[i]
			if (!(c in has)) continue
			line = sprintf("%-" w[0] "s", abbrev[c])
			row = c "," ts[c]
			for (k = 1; k <= nf; k++) {
				v = ((c, folders[k]) in val) ? val[c, folders[k]] + 0 : 0
				line = line sep sprintf("%" w[k] "s", v)
				row = row "," v
			}
			line = line sep sprintf("%" wt "s", total[c])
			print line
			print row "," total[c] > csv
		}
		close(csv)
	}
' "$DATA_FILE" -
mv -f "$CSV_FILE.tmp" "$CSV_FILE"
echo "Tabella salvata in: $CSV_FILE" >&2
