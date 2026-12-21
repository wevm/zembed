"""The closest name to a mistyped one, as CPython's `_suggestions` module computes it.

The distance counts edits over UTF-8 bytes: a move costs 2 and a case flip 1, as
`Python/suggestions.c` weighs them.
"""

_MAX_CANDIDATE_ITEMS = 750
_MAX_STRING_SIZE = 40
_MOVE_COST = 2
_CASE_COST = 1


def _substitution_cost(a, b):
    if a & 31 != b & 31:
        return _MOVE_COST
    if a == b:
        return 0
    if 65 <= a <= 90:
        a += 32
    if 65 <= b <= 90:
        b += 32
    return _CASE_COST if a == b else _MOVE_COST


def _distance(a, b, max_cost):
    start = 0
    while start < len(a) and start < len(b) and a[start] == b[start]:
        start += 1
    a, b = a[start:], b[start:]
    end = 0
    while end < len(a) and end < len(b) and a[-1 - end] == b[-1 - end]:
        end += 1
    if end:
        a, b = a[:-end], b[:-end]
    if not a or not b:
        return (len(a) + len(b)) * _MOVE_COST
    if len(a) > _MAX_STRING_SIZE or len(b) > _MAX_STRING_SIZE:
        return max_cost + 1
    if len(b) < len(a):
        a, b = b, a
    if (len(b) - len(a)) * _MOVE_COST > max_cost:
        return max_cost + 1
    row = [(i + 1) * _MOVE_COST for i in range(len(a))]
    result = 0
    for b_index, code in enumerate(b):
        distance = result = b_index * _MOVE_COST
        minimum = None
        for index, here in enumerate(a):
            substitute = distance + _substitution_cost(code, here)
            distance = row[index]
            result = min(min(result, distance) + _MOVE_COST, substitute)
            row[index] = result
            if minimum is None or result < minimum:
                minimum = result
        if minimum > max_cost:
            return max_cost + 1
    return result


def _generate_suggestions(candidates, item, /):
    """Returns the candidate in candidates that's closest to item"""
    if type(candidates) is not list:
        raise TypeError("candidates must be a list")
    if not isinstance(item, str):
        raise TypeError("_generate_suggestions() argument 2 must be str, not %s"
                        % type(item).__name__)
    for c in candidates:
        if not isinstance(c, str):
            raise TypeError("all elements in 'candidates' must be strings")
    if len(candidates) >= _MAX_CANDIDATE_ITEMS:
        return None
    name = item.encode("utf-8", "surrogatepass")
    best = None
    best_distance = None
    for c in candidates:
        if c == item:
            continue
        other = c.encode("utf-8", "surrogatepass")
        # No more than a third of the characters may change, and a match must beat the best.
        limit = (len(name) + len(other) + 3) * _MOVE_COST // 6
        if best_distance is not None:
            limit = min(limit, best_distance - 1)
        d = _distance(name, other, limit)
        if d > limit:
            continue
        if best is None or d < best_distance:
            best = c
            best_distance = d
    return best
