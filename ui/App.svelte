<script>
  import {onMount} from 'svelte';
  import {Theme, Stack, Cluster, Card, SummaryList, Button, IconButton, Switch, Badge, Alert, Input, Group, Affix, Spinner} from '@answerdotai/answerui/svelte';
  import {RefreshCw, Download, Trash, RotateCw, FileText, Copy, Check, ExternalLink, Plus, LogOut, KeyRound, X} from '@lucide/svelte';

  let s = $state({version: '', status: '', statusErr: false, loginItem: false, busy: null, login: null,
    pendingUpdate: null, deviceFlow: null, catalogs: [], installed: {}, items: [], states: {}});
  let cat = $state('');
  let copied = $state(false);
  let copyTimer;

  function post(m) { window.webkit?.messageHandlers?.imp?.postMessage(m); }

  function copyCode(code) {
    post({cmd: 'copyText', text: code});
    copied = true;
    clearTimeout(copyTimer);
    copyTimer = setTimeout(() => { copied = false; }, 2000);
  }

  function addCatalog(e) {
    e.preventDefault();
    const repo = cat.trim();
    if (!repo) return;
    post({cmd: 'addCatalog', repo});
    cat = '';
  }

  let byRepo = $derived(Object.fromEntries(Object.values(s.installed || {}).map(p => [p.repo, p])));
  let allItems = $derived.by(() => {
    const seen = new Set(), out = [];
    for (const it of s.items || []) { seen.add(it.repo); out.push(it); }
    for (const p of Object.values(s.installed || {})) {
      if (!seen.has(p.repo)) out.push({repo: p.repo, name: p.manifest.name, description: p.manifest.description || '', manifest: p.manifest});
    }
    return out;
  });

  function stateBadge(id) {
    const st = s.states?.[id];
    if (st === 'running') return {text: 'Running', tone: 'success'};
    if (st === 'restarting') return {text: 'Restarting', tone: 'warning'};
    if (st === 'paused') return {text: 'Paused', tone: 'neutral'};
    return {text: 'Stopped', tone: 'neutral'};
  }

  onMount(() => {
    window.render = next => { s = next; };
    post({cmd: 'ready'});
  });
</script>

<Theme space="0.5rem" text="0.875rem" class="shell">
  <Stack gap="0.75rem">
    <Cluster justify="between" align="center">
      <Cluster gap="0.5rem" align="center">
        <strong>Imp</strong>
        {#if s.version}<Badge tone="neutral">v{s.version}</Badge>{/if}
      </Cluster>
      <Cluster gap="0.35rem" align="center">
        {#if s.pendingUpdate}
          <Button size="sm" onclick={() => post({cmd: 'restartImp'})}>Restart for v{s.pendingUpdate}</Button>
        {/if}
        <Button size="sm" variant="secondary" onclick={() => post({cmd: 'update'})}><Download size={14} /> Updates</Button>
        <IconButton size="sm" variant="secondary" label="Refresh catalogs" onclick={() => post({cmd: 'refresh'})}><RefreshCw size={14} /></IconButton>
      </Cluster>
    </Cluster>

    {#if s.status}
      {#key s.status}
        <Alert tone={s.statusErr ? 'danger' : 'info'} dismissible ondismiss={() => post({cmd: 'clearStatus'})}>{s.status}</Alert>
      {/key}
    {/if}

    <Card gap="0.6rem">
      <Cluster justify="between" align="center">
        <span class="sect">Plugins &amp; Tools</span>
        {#if allItems.length}<span class="text-muted">{allItems.length}</span>{/if}
      </Cluster>
      {#if !allItems.length}
        <div class="text-muted">No catalog items yet. Add a catalog repository below or run an <code>.impsh</code> setup script.</div>
      {:else}
        <Stack gap="0.5rem">
          {#each allItems as it (it.repo)}
            {@const inst = byRepo[it.repo]}
            {@const m = it.manifest}
            {@const busy = s.busy === it.repo}
            {@const badge = inst && m?.kind === 'plugin' ? stateBadge(inst.manifest.id) : null}
            <div class="row">
              <div class="meta">
                <Cluster gap="0.4rem" align="center">
                  <strong>{it.name}</strong>
                  {#if inst}<Badge tone="neutral">v{inst.version}</Badge>{/if}
                  {#if badge}<Badge tone={badge.tone}>{badge.text}</Badge>{/if}
                </Cluster>
                <div class="text-muted desc" class:err={!!it.error}>{it.error || it.description || it.repo}</div>
              </div>
              <Cluster gap="0.35rem" align="center" wrap={false}>
                {#if busy}
                  <Button size="sm" variant="secondary" busy disabled>Installing</Button>
                {:else if inst}
                  {#if m?.kind === 'plugin'}
                    <Switch checked={inst.enabled} aria-label="Enable {it.name}" onchange={() => post({cmd: 'toggle', id: inst.manifest.id})} />
                  {/if}
                  <Group>
                    {#if m?.kind === 'plugin'}
                      <IconButton size="sm" variant="secondary" label="View log" onclick={() => post({cmd: 'openLog', id: inst.manifest.id})}><FileText size={14} /></IconButton>
                    {/if}
                    <IconButton size="sm" variant="secondary" label="Reinstall" disabled={!!s.busy} onclick={() => post({cmd: 'install', repo: it.repo})}><RotateCw size={14} /></IconButton>
                    <IconButton size="sm" variant="secondary" tone="danger" label="Uninstall" onclick={() => post({cmd: 'uninstall', id: inst.manifest.id})}><Trash size={14} /></IconButton>
                  </Group>
                {:else if m}
                  <Button size="sm" disabled={!!s.busy} onclick={() => post({cmd: 'install', repo: it.repo})}>Install</Button>
                {/if}
              </Cluster>
            </div>
          {/each}
        </Stack>
      {/if}
    </Card>

    <Card gap="0.6rem">
      <span class="sect">GitHub</span>
      {#if s.deviceFlow}
        <Stack gap="0.5rem">
          <Cluster justify="between" align="center">
            <code class="code">{s.deviceFlow.code}</code>
            <Cluster gap="0.35rem" align="center">
              <Button size="sm" variant="secondary" onclick={() => copyCode(s.deviceFlow.code)}>
                {#if copied}<Check size={14} /> Copied{:else}<Copy size={14} /> Copy Code{/if}
              </Button>
              <Button size="sm" onclick={() => post({cmd: 'openURL', url: s.deviceFlow.uri})}><ExternalLink size={14} /> Open GitHub</Button>
            </Cluster>
          </Cluster>
          <Cluster justify="between" align="center">
            <Spinner label="Waiting for browser approval…" />
            <Button size="sm" variant="secondary" onclick={() => post({cmd: 'cancelSignIn'})}>Cancel</Button>
          </Cluster>
        </Stack>
      {:else if s.login}
        <Cluster justify="between" align="center">
          <Cluster gap="0.4rem" align="center">
            <strong>@{s.login}</strong>
            <Badge tone="success">Connected</Badge>
          </Cluster>
          <Button size="sm" variant="secondary" onclick={() => post({cmd: 'signout'})}><LogOut size={14} /> Sign out</Button>
        </Cluster>
      {:else}
        <Cluster justify="between" align="center">
          <span class="text-muted">Sign in to access private team catalogs and releases.</span>
          <Button size="sm" onclick={() => post({cmd: 'signin'})}><KeyRound size={14} /> Sign in</Button>
        </Cluster>
      {/if}
    </Card>

    <Card gap="0.6rem">
      <span class="sect">General &amp; Catalogs</span>
      <SummaryList>
        <div>
          <dt>Launch at Login</dt>
          <dd class="end"><Switch checked={s.loginItem} aria-label="Launch at Login" onchange={() => post({cmd: 'toggleLogin'})} /></dd>
        </div>
      </SummaryList>
      <form onsubmit={addCatalog}>
        <Group style="width:100%">
          <Input bind:value={cat} placeholder="owner/repo (e.g. AnswerDotAI/imp-catalog)" style="flex:1" />
          <Button type="submit" size="sm" variant="secondary"><Plus size={14} /> Add</Button>
        </Group>
      </form>
      {#if s.catalogs?.length}
        <Cluster gap="0.4rem">
          {#each s.catalogs as c (c)}
            <Group>
              <Affix>{c}</Affix>
              <IconButton size="sm" variant="secondary" label="Remove {c}" onclick={() => post({cmd: 'removeCatalog', repo: c})}><X size={12} /></IconButton>
            </Group>
          {/each}
        </Cluster>
      {/if}
    </Card>
  </Stack>
</Theme>

<style>
  :global(body) { margin: 0; }
  :global(.shell) { padding: 14px 16px; min-height: 100vh; box-sizing: border-box; }
  .sect { font-size: 0.72rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; opacity: 0.65; }
  .row { display: flex; gap: 10px; align-items: center; justify-content: space-between; padding-top: 6px; border-top: 1px solid var(--color-border); }
  .row:first-child { padding-top: 0; border-top: 0; }
  .meta { min-width: 0; flex: 1; }
  .desc { font-size: 0.8rem; margin-top: 2px; overflow: hidden; text-overflow: ellipsis; }
  .desc.err { color: var(--color-danger, #dc2626); opacity: 1; }
  .code { font-size: 1.25rem; font-weight: 700; letter-spacing: 0.08em; user-select: all; }
  .end { display: flex; justify-content: flex-end; }
</style>
