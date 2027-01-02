# shellcheck shell=bash
# The cluster's certificates, all signed by one CA that lives on the control
# plane (openssl only). Two uses:
#
#   rusternetes-certs control-plane          at every start of rusternetes-certs.service
#   rusternetes-certs worker <name> <ip>     by hand: a tar of a worker's files on stdout
#
# <ip> is the address of the worker's default route, whatever address reaches
# the control plane: with another one, logs and exec fail on that worker. It
# can't be checked from here.
#
# The CA and the service-account key are made once. The other certificates are
# signed again at every start, so they never expire on a machine that reboots
# and always carry its current addresses.
umask 077

pki=/etc/rusternetes/pki
days=3650
usage="usage: rusternetes-certs control-plane | worker <name> <ip>
<ip>: the address of the worker's default route ('ip route get 192.0.2.1' on the
worker, after 'src'); with another one, kubectl logs and exec fail on that worker"

# issue <dir> <name> <subject> <extendedKeyUsage> <subjectAltName>
issue() {
	openssl req -x509 -CA "$pki/ca.crt" -CAkey "$pki/ca.key" \
		-config <(printf '[req]\ndistinguished_name=dn\n[dn]\n') \
		-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days "$days" \
		-subj "$3" \
		-addext "basicConstraints=critical,CA:FALSE" \
		-addext "keyUsage=critical,digitalSignature" \
		-addext "extendedKeyUsage=$4" \
		-addext "subjectAltName=$5" \
		-keyout "$1/$2.key" -out "$1/$2.crt" 2>/dev/null
}

# issue_node <dir> <node name> <subjectAltName of its HTTPS server>
issue_node() {
	issue "$1" server "/CN=$2" serverAuth "$3"
	# The name and group the API server's node authorizer expects
	# (crates/common/src/authz.rs).
	issue "$1" kubelet-client "/O=system:nodes/CN=system:node:$2" clientAuth "DNS:$2"
}

case "${1-}" in
control-plane)
	name="$(uname -n)"
	mkdir -p "$pki"
	if [ ! -s "$pki/ca.crt" ]; then
		openssl req -x509 -config <(printf '[req]\ndistinguished_name=dn\n[dn]\n') \
			-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days "$days" \
			-subj "/CN=rusternetes-ca" \
			-addext "basicConstraints=critical,CA:TRUE" \
			-addext "keyUsage=critical,keyCertSign,cRLSign" \
			-addext "subjectKeyIdentifier=hash" \
			-keyout "$pki/ca.key" -out "$pki/ca.crt" 2>/dev/null
	fi
	# RSA: the only kind read from this path (crates/common/src/auth.rs, new_auto)
	if [ ! -s "$pki/sa.pub" ]; then
		openssl genrsa -out "$pki/sa.key" 2048 2>/dev/null
		openssl rsa -in "$pki/sa.key" -pubout -out "$pki/sa.pub" 2>/dev/null
	fi

	# 10.96.0.1 is the `kubernetes` Service, fixed in
	# crates/api-server/src/bootstrap.rs: how pods reach the API server.
	san="DNS:$name,DNS:localhost,IP:127.0.0.1,IP:10.96.0.1"
	san+=",DNS:kubernetes,DNS:kubernetes.default,DNS:kubernetes.default.svc"
	san+=",DNS:kubernetes.default.svc.cluster.local"
	for address in $(ip -4 -o addr show scope global | awk '{ sub("/.*", "", $4); print $4 }'); do
		san+=",IP:$address"
	done
	issue_node "$pki" "$name" "$san"

	issue "$pki" admin "/O=system:masters/CN=kubernetes-admin" clientAuth "DNS:kubernetes-admin"
	export KUBECONFIG=/etc/rusternetes/admin.conf
	kubectl config set-cluster rusternetes --server=https://127.0.0.1:6443 \
		--certificate-authority="$pki/ca.crt" --embed-certs
	kubectl config set-credentials admin \
		--client-certificate="$pki/admin.crt" --client-key="$pki/admin.key" --embed-certs
	kubectl config set-context rusternetes --cluster=rusternetes --user=admin
	kubectl config use-context rusternetes
	;;
worker)
	name="${2:?$usage}"
	address="${3:?$usage}"
	dir="$(mktemp -d)"
	trap 'rm -rf "$dir"' EXIT
	issue_node "$dir" "$name" "DNS:$name,IP:$address"
	cp "$pki/ca.crt" "$dir/"
	tar -C "$dir" -c ca.crt server.crt server.key kubelet-client.crt kubelet-client.key
	;;
*)
	echo "$usage" >&2
	exit 1
	;;
esac
