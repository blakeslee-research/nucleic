# hydrangeaOS shell environment (hydrashell-default-shell).
#
# Deliberately does NOT export NUCLEIC_REAL_BASH: hydrashell's fallback target is an operator
# lever, and operator levers now come from the trusted policy file (/etc/nucleic/hydrashell.conf,
# HYDRASHELL.md §4.3), never from the environment — which is the agent's to write. hydrashell carries
# /usr/bin/bash.real as its compiled-in default anyway, so the export bought nothing but a
# published bypass.
[ -n "${SHELL:-}" ] || export SHELL=/usr/local/bin/hydrashell
