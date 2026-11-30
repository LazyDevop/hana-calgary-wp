#!/usr/bin/env bash
# Simulation complète d'un déploiement, SANS toucher au VPS.
#
# Reproduit un « faux VPS » sur la machine qui exécute le script (runner GitHub ou poste local
# avec Docker) : même docker-compose.yml, même script deploy/remote-deploy.sh que sur le vrai VPS.
#
#   1. premier déploiement + installation de WordPress, activation de tous les plugins ;
#   2. tests du site : pages, permaliens, noindex, e-mails bloqués, écriture des médias, erreurs PHP ;
#   3. mise à jour vers une nouvelle version, avec sauvegarde de la base : les données doivent survivre ;
#   4. déploiement d'une version volontairement cassée : le retour arrière automatique doit
#      remettre la version précédente en ligne.
#
# Usage : simulate-deploy.sh <image_sans_tag> <tag>      ex. simulate-deploy.sh hana-sim ci
# Options (variables d'environnement) : SIM_PORT (défaut 8089), SIM_DIR (défaut : dossier temporaire)
set -Eeuo pipefail

IMAGE_REPO="$1"
SRC_TAG="$2"
PORT="${SIM_PORT:-8089}"
URL="http://localhost:$PORT"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SIM="${SIM_DIR:-$(mktemp -d)}"
DEPLOY=(bash "$ROOT/deploy/remote-deploy.sh")
export HANA_SKIP_PULL=1 HEALTH_TRIES=12   # images locales, pas de registre

step() { echo; echo "================ $* ================"; }
ok()   { echo "  OK  $*"; }
fail() { echo "::error::Simulation : $*"; exit 1; }
rnd()  { local s; s="$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"; printf '%s' "${s:0:${1:-40}}"; }
dc()   { (cd "$SIM" && docker compose "$@"); }
wp()   { dc exec -T -u www-data wordpress wp "$@"; }
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$1"; }
env_tag() { sed -n 's/^IMAGE_TAG=//p' "$SIM/.env"; }

cleanup() {
	status=$?
	if [ "$status" -ne 0 ] && [ -f "$SIM/.env" ]; then
		echo "---- derniers journaux WordPress ----"
		dc logs --tail=80 wordpress || true
	fi
	if [ -f "$SIM/.env" ]; then dc down -v --remove-orphans > /dev/null 2>&1 || true; fi
	docker image rm "$IMAGE_REPO:sim-1" "$IMAGE_REPO:sim-2" "$IMAGE_REPO:sim-broken" > /dev/null 2>&1 || true
	exit "$status"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
step "Préparation du faux VPS ($SIM)"
docker image inspect "$IMAGE_REPO:$SRC_TAG" > /dev/null || fail "image $IMAGE_REPO:$SRC_TAG introuvable"
docker tag "$IMAGE_REPO:$SRC_TAG" "$IMAGE_REPO:sim-1"
docker tag "$IMAGE_REPO:$SRC_TAG" "$IMAGE_REPO:sim-2"
# Version cassée : wp-login.php renvoie une erreur 500 → le contrôle de santé doit échouer.
printf 'FROM %s\nRUN printf "<?php http_response_code(500);" > /usr/src/wordpress/wp-login.php\n' \
	"$IMAGE_REPO:$SRC_TAG" | docker build -q -t "$IMAGE_REPO:sim-broken" - > /dev/null

cp "$ROOT/deploy/docker-compose.yml" "$SIM/"
DB_PASSWORD="$(rnd)"
{
	echo "HANA_ENV=sim"
	echo "IMAGE_REPO=$IMAGE_REPO"
	echo "IMAGE_TAG="
	echo "HTTP_PORT=$PORT"
	echo "WP_HOME=$URL"
	echo "WP_ENVIRONMENT_TYPE=staging"
	echo "WP_DEBUG=false"
	echo "HANA_MAIL_DISABLED=1"
	echo "DB_NAME=hana"
	echo "DB_USER=hana"
	echo "DB_PASSWORD=$DB_PASSWORD"
	echo "DB_ROOT_PASSWORD=$(rnd)"
	for k in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do
		echo "WORDPRESS_$k=$(rnd 64)"
	done
} > "$SIM/.env"
mkdir -p "$SIM/data/uploads" "$SIM/data/mysql"
# Comme sur le VPS : le dossier des médias appartient à www-data (uid 33).
if [ "$(uname -s)" = Linux ]; then sudo chown 33:33 "$SIM/data/uploads"; fi
ok "faux VPS prêt"

# ------------------------------------------------------------------------------
step "1. Premier déploiement (sim-1)"
"${DEPLOY[@]}" "$SIM" sim-1 "$URL" no
[ "$(env_tag)" = sim-1 ] || fail "IMAGE_TAG devrait valoir sim-1"
ok "déployé"

wp core install --url="$URL" --title="HANA simulation" --admin_user=sim-admin \
	--admin_password="$(rnd)" --admin_email=admin@example.com --skip-email > /dev/null
wp theme activate kadence > /dev/null
out="$(wp plugin activate --all 2>&1)" || { echo "$out"; fail "activation des plugins"; }
echo "$out" | grep -qiE 'fatal|parse error' && { echo "$out"; fail "erreur PHP à l'activation des plugins"; }
inactive="$(wp plugin list --status=inactive --field=name)"
[ -z "$inactive" ] || fail "plugins restés inactifs : $inactive"
ok "WordPress installé, $(wp plugin list --status=active --format=count) plugins actifs, thème Kadence"

wp rewrite structure '/%postname%/' > /dev/null
wp post create --post_type=page --post_status=publish --post_title="Simulation" --post_name=simulation > /dev/null

# ------------------------------------------------------------------------------
step "2. Tests du site"
for path in / /simulation/ /wp-login.php /feed/; do
	code="$(http_code "$URL$path")"
	[ "$code" = 200 ] || fail "$path répond $code (attendu 200)"
	ok "$path → 200"
done
code="$(http_code "$URL/cette-page-n-existe-pas/")"
[ "$code" = 404 ] || fail "page inexistante répond $code (attendu 404)"
ok "page inexistante → 404"

curl -sI "$URL/" | grep -qi '^x-robots-tag:.*noindex' || fail "en-tête X-Robots-Tag noindex absent hors production"
ok "noindex envoyé hors production"

mail_out="$(wp eval 'var_export( wp_mail( "visiteur@example.com", "Simulation", "test" ) );' 2>&1)"
echo "$mail_out" | grep -q "true" || fail "wp_mail n'a pas simulé l'envoi : $mail_out"
echo "$mail_out" | grep -q "e-mail non envoyé" || fail "e-mail non intercepté par hana-environment : $mail_out"
ok "e-mails bloqués et journalisés"

dc exec -T -u www-data wordpress sh -c 'echo ok > wp-content/uploads/sim-write-test.txt' \
	|| fail "www-data ne peut pas écrire dans wp-content/uploads"
ok "médias : écriture possible"

wp core is-installed || fail "WordPress ne se voit pas installé"
[ "$(wp option get home)" = "$URL" ] || fail "option home incorrecte"
ok "WP_HOME appliqué ($URL)"

# ------------------------------------------------------------------------------
step "3. Mise à jour vers sim-2, avec sauvegarde de la base"
"${DEPLOY[@]}" "$SIM" sim-2 "$URL" yes
[ "$(env_tag)" = sim-2 ] || fail "IMAGE_TAG devrait valoir sim-2"
backup="$(find "$SIM/backups" -name 'db-*.sql.gz' 2>/dev/null | head -n1)"
[ -n "$backup" ] || fail "aucune sauvegarde créée"
[ "$(gzip -dc "$backup" | grep -c 'CREATE TABLE')" -gt 10 ] || fail "sauvegarde vide ou incomplète"
ok "sauvegarde créée : $(basename "$backup")"
[ "$(http_code "$URL/simulation/")" = 200 ] || fail "la page créée avant la mise à jour a disparu"
ok "base conservée (page créée avant la mise à jour toujours en ligne)"
dc exec -T wordpress test -f wp-content/uploads/sim-write-test.txt || fail "médias perdus pendant la mise à jour"
ok "médias conservés"

# ------------------------------------------------------------------------------
step "4. Version cassée : le retour arrière doit s'enclencher"
if "${DEPLOY[@]}" "$SIM" sim-broken "$URL" no; then
	fail "le déploiement d'une version cassée aurait dû échouer"
fi
[ "$(env_tag)" = sim-2 ] || fail "retour arrière non effectué (IMAGE_TAG=$(env_tag))"
for _ in $(seq 1 12); do [ "$(http_code "$URL/wp-login.php")" = 200 ] && break; sleep 5; done
[ "$(http_code "$URL/wp-login.php")" = 200 ] || fail "le site ne répond pas après le retour arrière"
[ "$(http_code "$URL/simulation/")" = 200 ] || fail "contenu perdu après le retour arrière"
ok "échec détecté, version sim-2 remise en ligne, contenu intact"

# ------------------------------------------------------------------------------
step "Erreurs PHP dans les journaux"
if dc logs wordpress 2>&1 | grep -E 'PHP (Fatal|Parse) error'; then
	fail "erreurs PHP fatales dans les journaux"
fi
ok "aucune erreur PHP fatale"

echo
echo "SIMULATION RÉUSSIE : installation, mise à jour, sauvegarde et retour arrière fonctionnent."
