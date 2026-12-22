def merge(intervals):
    """Merge overlapping intervals into a sorted list of disjoint ones."""
    merged = []
    for start, end in intervals:
        if merged and start < merged[-1][1]:
            merged[-1] = (merged[-1][0], end)
        else:
            merged.append((start, end))
    return merged


def total_length(intervals):
    """The length of the union of the intervals."""
    return sum(end - start for start, end in merge(intervals))
