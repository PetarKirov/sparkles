/// Where a paragraph may be parted: the page's policy, apart from its geometry.
module sparkles.paged.policy;

@safe pure nothrow @nogc:

/**
How many of `total` lines to put where `room` fit, leaving at least `orphans`
here and `widows` for the next page. 0: none, start on the next page.
A paragraph too short to part so is kept whole.
*/
uint linesHere(uint total, uint room, uint orphans, uint widows)
{
    if (total <= room)
        return total;
    // `total - n >= widows` and `n <= room`.
    const most = total > widows ? total - widows : 0;
    const n = room < most ? room : most;
    return n >= (orphans ? orphans : 1) ? n : 0;
}

/// The fewest lines `linesHere` ever puts anywhere but the end.
uint leastLines(uint total, uint orphans, uint widows)
    => total < orphans + widows ? total : orphans ? orphans : 1;

///
@("paged.policy.linesHere")
unittest
{
    assert(linesHere(5, 5, 2, 2) == 5);  // it fits
    assert(linesHere(5, 4, 2, 2) == 3);  // one line alone would go over: take two
    assert(linesHere(5, 2, 2, 2) == 2);
    assert(linesHere(5, 1, 2, 2) == 0);  // one line alone would stay
    assert(linesHere(3, 2, 2, 2) == 0);  // no way to part three
    assert(linesHere(4, 3, 2, 2) == 2);
    assert(linesHere(9, 7, 1, 1) == 7 && linesHere(2, 0, 1, 1) == 0);
}

@("paged.policy.exhaustive")
unittest
{
    foreach (total; 1 .. 12)
        foreach (room; 0 .. 14)
            foreach (orphans; 1 .. 4)
                foreach (widows; 1 .. 4)
                {
                    const n = linesHere(total, room, orphans, widows);
                    assert(n <= room && n <= total);
                    assert(n == 0 || n == total || n >= orphans && total - n >= widows);
                    // None only where no legal part fits.
                    bool any = total <= room;
                    foreach (k; orphans .. room + 1)
                        any |= k < total && total - k >= widows;
                    assert((n != 0) == any);
                    if (n && n != total)
                        assert(n >= leastLines(total, orphans, widows));
                }
}
