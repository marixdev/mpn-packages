#!/bin/sh
# For the disposable builder or a fresh Alpine 3.25 container only.
set -eu
version="${1:?PHP version}"
echo "$version" | grep -Eq '^(5\.6|7\.[0-4]|8\.[0-2])\.[0-9]+$'
mm="${version%.*}"
slot="$(printf %s "$mm" | tr -d .)"
prefix="/opt/mpn/php/$mm"
if [ "${2:-}" = artifact ]; then
  case "$(uname -m)" in x86_64) arch=amd64;; aarch64) arch=arm64;; *) exit 2;; esac
  cd /out
  sha256sum -c SHA256SUMS
  test ! -e "$prefix"
  # Dependencies are derived from the ELF NEEDED fields of the tested artifact.
  set -- ca-certificates fcgi curl xz tar
  while IFS= read -r lib; do
    echo "$lib" | grep -Eq '^[A-Za-z0-9_.+-]+$'
    set -- "$@" "so:$lib"
  done < runtime-libraries.txt
  apk add --no-cache "$@"
  tar -xJf "php-$version-alpine3.25-$arch.tar.xz" -C /
fi
"$prefix/bin/php" -v
test "$("$prefix/bin/php" -r 'echo PHP_VERSION;')" = "$version"
"$prefix/bin/php" -r 'foreach (["mysqli","pdo_mysql","pgsql","pdo_pgsql","pdo_sqlite","sqlite3","curl","openssl","zip","mbstring","gd","xml","Zend OPcache"] as $m) { if (!extension_loaded($m)) {fwrite(STDERR, "missing $m\n"); exit(1);} } $db=new SQLite3(":memory:"); if ($db->querySingle("SELECT 42") != 42) exit(1); echo OPENSSL_VERSION_TEXT, PHP_EOL;'
"$prefix/bin/php" -r 'foreach (array("bcmath","exif","ftp","soap","sockets") as $m) { if (!extension_loaded($m)) {fwrite(STDERR,"missing optional $m\n"); exit(1);} } if (bcadd("2","3")!=="5" || !class_exists("SoapClient") || !function_exists("socket_create") || !function_exists("ftp_connect") || !function_exists("exif_read_data")) exit(1);'
"$prefix/bin/php" -n -r 'foreach(array("bcmath","exif","ftp","soap","sockets") as $m) {if (extension_loaded($m)) {fwrite(STDERR,"not shared: $m\n"); exit(1);}}'
if [ "$mm" = 5.6 ]; then
  "$prefix/bin/php" -r 'exit(extension_loaded("mysql") ? 0 : 1);'
fi
# Exercise GD decoding from a PHP stream, not just extension registration.
"$prefix/bin/php" -r '$tmp=tempnam(sys_get_temp_dir(),"mpngd"); $im=imagecreatetruecolor(8,8); if(!imagejpeg($im,$tmp)) exit(1); $uri="data://image/jpeg;base64,".base64_encode(file_get_contents($tmp)); $decoded=imagecreatefromjpeg($uri); unlink($tmp); if(!$decoded || imagesx($decoded)!==8) exit(1);'
# TLS through PHP streams and through libcurl must both operate independently.
"$prefix/bin/php" -d default_socket_timeout=20 -r '$r=file_get_contents("https://www.php.net/"); exit($r===false ? 1 : 0);'
"$prefix/bin/php" -r '$c=curl_init("https://www.php.net/"); curl_setopt($c,CURLOPT_RETURNTRANSFER,true); curl_setopt($c,CURLOPT_TIMEOUT,30); $r=curl_exec($c); exit($r===false ? 1 : 0);'
sock="/run/mpn-php$slot-test.sock"
pid="/run/mpn-php$slot-fpm.pid"
pool="$prefix/etc/php-fpm.d/test.conf"
test ! -e "$pool"
cleanup() {
  if [ -s "$pid" ]; then kill "$(cat "$pid")" 2>/dev/null || true; fi
  rm -f "$pool"
}
trap cleanup EXIT
mkdir -p /srv/php-test
printf '%s\n' '<?php $db=new SQLite3(":memory:"); echo "PHP_FPM_OK ".PHP_VERSION." ".$db->querySingle("SELECT 42");' >/srv/php-test/index.php
cat > "$pool" <<EOF
[test]
user = nobody
group = nobody
listen = $sock
listen.mode = 0600
pm = ondemand
pm.max_children = 1
EOF
"$prefix/sbin/php-fpm" -t
"$prefix/sbin/php-fpm"
for i in $(seq 1 10); do test -S "$sock" && break; sleep 1; done
SCRIPT_FILENAME=/srv/php-test/index.php REQUEST_METHOD=GET cgi-fcgi -bind -connect "$sock" | grep -F "PHP_FPM_OK $version 42"
echo "PHP_RUNTIME_PASS $version"

# Verify PostgreSQL authentication against an actual server in the clean runtime
# container. This checks native libpq and legacy PDO/pgsql bindings with SCRAM.
if [ "${2:-}" = artifact ]; then
  apk add --no-cache openrc postgresql18 postgresql18-client postgresql18-openrc
  printf '\nrc_sys="docker"\n' >> /etc/rc.conf
  mkdir -p /run/openrc
  printf 'default\n' > /run/openrc/softlevel
  cat >/etc/init.d/container-net <<'SERVICE'
#!/sbin/openrc-run
depend() { provide net; }
start() { ip route >/dev/null; }
SERVICE
  chmod +x /etc/init.d/container-net
  rc-update add container-net default
  rc-service container-net start
  pg_versions set-default 18
  data=/var/lib/postgresql/18/data
  printf 'pg_version=18\nconf_dir=%s\nauto_setup=no\n' "$data" >/etc/conf.d/postgresql
  rc-service postgresql setup
  printf "local all all peer\nhost all all 127.0.0.1/32 scram-sha-256\n" >"$data/pg_hba.conf"
  printf "\nlisten_addresses='127.0.0.1'\npassword_encryption='scram-sha-256'\n" >>"$data/postgresql.conf"
  rc-service postgresql start
  su -s /bin/sh postgres -c "psql -X -v ON_ERROR_STOP=1 -d postgres -c \"CREATE ROLE mpn_fixture LOGIN PASSWORD 'FixturePassword123';\""
  "$prefix/bin/php" -r '$db=pg_connect("host=127.0.0.1 dbname=postgres user=mpn_fixture password=FixturePassword123"); if (!$db || pg_fetch_result(pg_query($db,"SELECT 42"),0,0)!=="42") exit(1); $pdo=new PDO("pgsql:host=127.0.0.1;dbname=postgres","mpn_fixture","FixturePassword123"); exit((int)$pdo->query("SELECT 42")->fetchColumn()===42 ? 0 : 1);'
  rc-service postgresql stop
  echo "PHP_POSTGRES_SCRAM_PASS $version"
fi
