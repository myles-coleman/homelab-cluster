package main

import future.keywords.if
import future.keywords.in

# Rule 5: HTTPRoutes must attach to the TLS listener explicitly and spell out
# the backend reference.
#
# AGENTS.md documents both halves:
#
#   * an omitted sectionName attaches to every Gateway listener, including the
#     plaintext one, so the route can bypass TLS;
#   * omitted backendRef defaults leave the object permanently OutOfSync because
#     ArgoCD compares the live defaulted object with the omission.
#
# The parent values are this repository's contract (traefik-gateway in traefik),
# not a generic Gateway rule.

deny contains msg if {
	some document in input
	route := document.contents
	route.kind == "HTTPRoute"
	some ref in object.get(object.get(route, "spec", {}), "parentRefs", [])
	not valid_parent(ref)
	msg := sprintf(
		"%s: HTTPRoute/%s parentRef must target Gateway traefik-gateway in traefik on sectionName websecure (got group=%q kind=%q name=%q namespace=%q sectionName=%q)",
		[
			document.path,
			name_of(route),
			object.get(ref, "group", ""),
			object.get(ref, "kind", ""),
			object.get(ref, "name", ""),
			object.get(ref, "namespace", ""),
			object.get(ref, "sectionName", ""),
		],
	)
}

valid_parent(ref) if {
	object.get(ref, "group", "") == "gateway.networking.k8s.io"
	object.get(ref, "kind", "") == "Gateway"
	object.get(ref, "name", "") == "traefik-gateway"
	object.get(ref, "namespace", "") == "traefik"
	object.get(ref, "sectionName", "") == "websecure"
}

deny contains msg if {
	some document in input
	route := document.contents
	route.kind == "HTTPRoute"
	some rule in object.get(object.get(route, "spec", {}), "rules", [])
	some ref in object.get(rule, "backendRefs", [])
	not valid_backend(ref)
	msg := sprintf(
		"%s: HTTPRoute/%s backendRef must state group, kind, name, port and weight (got %v)",
		[document.path, name_of(route), ref],
	)
}

valid_backend(ref) if {
	ref.group == ""
	ref.kind == "Service"
	ref.name != ""
	ref.port != 0
	ref.weight != 0
}

# A TraefikService backend has no port. It still has to state its group, kind,
# name and weight, or ArgoCD's defaulted comparison leaves it OutOfSync.
valid_backend(ref) if {
	ref.group != ""
	ref.kind != ""
	ref.name != ""
	ref.weight != 0
}
