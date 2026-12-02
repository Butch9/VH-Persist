#!/usr/bin/env bash
# Vérification statique : syntaxe Lua 5.4, luacheck, JSON des locales,
# cohérence des events réseau et des clés de locale.
set -u
cd "$(dirname "$0")/.."
fail=0

echo "== luac -p (syntaxe Lua 5.4)"
while IFS= read -r f; do
    luac5.4 -p "$f" || fail=1
done < <(find . -name '*.lua' -not -path './.git/*')

echo "== luacheck"
luacheck . -q || fail=1

echo "== locales JSON"
for f in locales/*.json; do
    python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$f" || { echo "JSON invalide : $f"; fail=1; }
done
python3 - <<'PY' || fail=1
import json, re, glob, sys
fr = json.load(open('locales/fr.json')); en = json.load(open('locales/en.json'))
ok = True
if set(fr) != set(en):
    print('Clés FR/EN différentes :', sorted(set(fr) ^ set(en))); ok = False
used = set()
for f in glob.glob('**/*.lua', recursive=True):
    used |= set(re.findall(r"\bL\('([a-z0-9_]+)'\s*[,)]", open(f, encoding='utf-8').read()))
missing = sorted(k for k in used if k not in fr)
if missing:
    print('Clés de locale utilisées mais absentes :', missing); ok = False
sys.exit(0 if ok else 1)
PY

echo "== events réseau (émis ↔ enregistrés)"
python3 - <<'PY' || fail=1
import re, glob, sys
src = {f: open(f, encoding='utf-8').read() for f in glob.glob('**/*.lua', recursive=True)}
def scan(pattern, files):
    out = set()
    for f in files:
        out |= set(re.findall(pattern, src[f]))
    return out
server = [f for f in src if f.startswith('server/') or f.endswith('server.lua')]
client = [f for f in src if f.startswith('client/') or f.endswith('client.lua')]
s_reg = scan(r"RegisterNetEvent\('(qbx_persistence:server:[\w:]+)'", server)
c_reg = scan(r"RegisterNetEvent\('(qbx_persistence:client:[\w:]+)'", client)
c_emit = scan(r"TriggerServerEvent\('(qbx_persistence:[\w:]+)'", client)
# émis par le serveur : tout littéral 'qbx_persistence:client:...' (TriggerClientEvent direct ou via un helper)
s_emit = scan(r"'(qbx_persistence:client:[\w:]+)'", server)  # TriggerClientEvent / TriggerLatentClientEvent / helpers
s_cb = scan(r"(?:lib\.callback\.register|staffCallback)\('(qbx_persistence:[\w:]+)'", server)
c_cb = scan(r"lib\.callback\.await\('(qbx_persistence:[\w:]+)'", client)
ok = True
for e in sorted(c_emit - s_reg): print('Émis par le client mais non enregistré côté serveur :', e); ok = False
for e in sorted(s_emit - c_reg): print('Émis par le serveur mais non enregistré côté client :', e); ok = False
for e in sorted(s_reg - c_emit): print('Enregistré côté serveur mais jamais émis :', e)
for e in sorted(c_reg - s_emit): print('Enregistré côté client mais jamais émis :', e)
for e in sorted(c_cb - s_cb): print('Callback appelé mais non enregistré :', e); ok = False
print(f'{len(s_reg)} events serveur, {len(c_reg)} events client, {len(s_cb)} callbacks')
sys.exit(0 if ok else 1)
PY

echo "== contrôles statiques (config lue, gardes réseau, motifs interdits)"
out=$(lua5.4 tools/static_check.lua 2>&1) || fail=1
echo "$out" | tail -2

echo "== validation de la configuration"
out=$(lua5.4 tools/config_test.lua 2>&1) || { fail=1; echo "$out" | grep -v '^.5\[qbx'; }
echo "$out" | tail -1

echo "== tests unitaires"
lua5.4 tools/test_pure.lua || fail=1
echo "== simulation serveur"
out=$(lua5.4 tools/sim_test.lua 2>&1) || fail=1
echo "$out" | tail -2
echo "== simulation client"
out=$(lua5.4 tools/client_test.lua 2>&1) || fail=1
echo "$out" | tail -1
echo "== fuzz (5 graines)"
for seed in 1 2 3 42 20261201; do
    out=$(lua5.4 tools/fuzz_test.lua $seed 2>&1) || { fail=1; echo "$out"; }
done
echo "$out" | tail -1
echo "== SQL (MariaDB réelle)"
if command -v mariadb >/dev/null 2>&1 && mariadb -e 'SELECT 1' >/dev/null 2>&1; then
    out=$(lua5.4 tools/db_test.lua 2>&1) || fail=1
    echo "$out" | tail -1
else
    echo "ignoré : aucun serveur MariaDB local accessible"
fi

if [ "${RESMON:-0}" = "1" ]; then
    echo "== resmon simulé (3 exécutions + 1 comptage d'instructions par scénario)"
    lua5.4 tools/resmon_sim.lua | tail -15
fi

if [ $fail -eq 0 ]; then echo "OK"; else echo "ÉCHEC"; fi
exit $fail
