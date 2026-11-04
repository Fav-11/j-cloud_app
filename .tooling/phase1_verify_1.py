# Phase 1 step 7 — inspect the pairing-wiring and local-pool-client sites in api_service.dart.
_read = [
    ('[0] services/api_service.dart', 4055, 4130),    # start of secure pairing: getLaptopClient/init
    ('[1] services/api_service.dart', 4270, 4345),    # open pairing + claim
    ('[2] services/api_service.dart', 4345, 4425),  # reveal/commit pairing
    (
        '[3] services/api_service.dart',
        4425,
        4510,
    ),  # pairOnlineReturningToken -> laptop client + pool teardown
    ('[4] services/api_service.dart', 2825, 3105),  # local upload / download wire-ups
]

for name, start, stop in _read:
    with open('../lib/services/api_service.dart', 'r', encoding='utf-8') as f:
        lines = f.readlines()
    print(f'\n### {name} ({start}-{stop}) ---')
    for num in range(start, min(stop, len(lines)) + 1):
        print(num, lines[num - 1], end='')
print('\n--- DONE ---')
