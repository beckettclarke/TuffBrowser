// Run only in uBlock Origin Lite's own empty extension page.
async want => {
    const say = (what, args = {}) => chrome.runtime.sendMessage({ what, ...args });
    const { rulesets } = await say('getDefaultConfig');
    for (const option of ['setAutoReload', 'setShowBlockedCount', 'setStrictBlockMode']) {
        await say(option, { state: false });
    }
    await say('setFilteringModeDetails', {
        modes: { none: want.allowed, basic: [], optimal: [], complete: ['all-urls'] }
    });
    const lists = [...new Set([...rulesets, ...want.lists])];
    const enabled = await say('getEnabledRulesets');
    if (lists.length !== enabled.length || lists.some(id => !enabled.includes(id))) {
        await say('applyRulesets', { enabledRulesets: lists });
    }
    if ((await say('getSandboxFilters') ?? '') !== want.mine) {
        await say('setSandboxFilters', { text: want.mine });
    }
    const hidden = new Map(want.hidden);
    for (const [hostname, selectors] of await say('getAllCustomFilters') ?? []) {
        const gone = selectors.filter(s => !hidden.get(hostname)?.includes(s));
        if (gone.length) await say('removeCustomFilters', { hostname, selectors: gone });
    }
    if (hidden.size) await say('addManyCustomFilters', { entries: want.hidden });
}
