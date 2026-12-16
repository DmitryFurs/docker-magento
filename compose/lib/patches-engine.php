<?php

declare(strict_types=1);

final class PatchesEngine
{
    private const DEFAULT_LEVELS = [1, 0, 2, 4];
    private const HUNK_PATTERN = '/^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/';

    private string $cacheDirectory;
    private string $workDirectory;
    private array $levels = [];
    private array $lockedPackages = [];
    private int $counter = 0;

    public function __construct(
        private readonly string $root,
        private readonly string $inputDirectory,
        private readonly array $excluded,
        private readonly bool $refresh
    ) {
        $this->cacheDirectory = (getenv('HOME') ?: '/var/www') . '/.cache/patches-pristine';
        $this->workDirectory = $this->cacheDirectory . '/.work-' . bin2hex(random_bytes(6));
    }

    public function run(): array
    {
        $input = $this->readJson($this->inputDirectory . '/input.json');
        $lock = $this->readJson($this->inputDirectory . '/composer.lock');
        $this->levels = $input['levels'];
        foreach (array_merge($lock['packages'] ?? [], $lock['packages-dev'] ?? []) as $package) {
            $this->lockedPackages[$package['name']] = $package;
        }

        $this->makeDirectory($this->workDirectory);
        register_shutdown_function($this->cleanUp(...));

        $patches = [];
        foreach ($input['entries'] as $entry) {
            if (!in_array($entry['package'] . ':' . $entry['label'], $this->excluded, true)) {
                $patches[$entry['package']][] = $entry;
            }
        }

        $pristine = $this->fetchPackages(array_intersect_key($this->lockedPackages, $patches));
        $results = [];
        foreach ($patches as $packageName => $entries) {
            array_push($results, ...$this->testPackage((string)$packageName, $entries, $pristine));
        }

        return array_merge($results, $this->findStaleFiles($input));
    }

    private function testPackage(string $packageName, array $entries, array $pristine): array
    {
        $isLocked = isset($this->lockedPackages[$packageName]);
        $results = [];
        $testable = [];
        $foreign = [];
        foreach ($entries as $index => $entry) {
            $file = $entry['file'] ? $this->inputDirectory . '/' . $entry['file'] : null;
            unset($entry['file']);
            if ($file) {
                $foreign[$index] = $this->describeForeignPackages($file, $packageName);
            }
            if ($entry['kind'] === 'remote') {
                $entry += $this->status('remote', ['remote patches are not tested']);
            } elseif (!$file) {
                $entry += $this->status('missing', ['patch file does not exist']);
            } elseif ($isLocked) {
                $testable[$index] = $file;
            } elseif ($foreign[$index]) {
                $entry += $this->status('wrong-module', $foreign[$index]);
            } else {
                $suggestion = $this->suggestPackages($file, $packageName);
                $entry += $suggestion
                    ? $this->status('wrong-module', ['package is not in composer.lock', ...$suggestion])
                    : $this->status('orphan', ['package is not in composer.lock']);
            }
            $results[$index] = $entry;
        }
        if (!$testable) {
            return $results;
        }

        $levels = $this->getLevels($packageName);
        $state = $this->stagePackage($pristine[$packageName], $testable);
        $merged = $this->findMerged($state, array_diff_key($testable, array_filter($foreign)), $levels);

        foreach ($testable as $index => $patchFile) {
            if (isset($merged[$index])) {
                $version = $this->lockedPackages[$packageName]['version'];
                $results[$index] += $this->status('merged', ['already part of ' . $packageName . ' ' . $version]);
                continue;
            }
            [$result, $state] = $this->testPatch($state, $patchFile, $levels);
            if ($foreign[$index]) {
                $result = $this->status('wrong-module', [...$foreign[$index], 'test result: ' . $result['status']]);
            } elseif ($result['status'] === 'broken') {
                $suggestion = $this->suggestPackages($patchFile, $packageName, $pristine[$packageName]);
                $result = $suggestion ? $this->status('wrong-module', $suggestion) : $result;
            }
            $results[$index] += $result;
        }

        return $results;
    }

    private function describeForeignPackages(string $patchFile, string $packageName): array
    {
        $own = false;
        $foreign = [];
        foreach ($this->parsePatch($patchFile)['paths'] as $path) {
            if (!preg_match('#^(?:[ab]/)?vendor/([^/]+/[^/]+)/#', $path, $matches)) {
                continue;
            }
            if ($matches[1] === $packageName) {
                $own = true;
            } elseif (isset($this->lockedPackages[$matches[1]])) {
                $foreign[$matches[1]] = true;
            }
        }
        if (!$foreign) {
            return [];
        }
        $details = ['registered for ' . $packageName . ', but changes files of ' . implode(', ', array_keys($foreign))];
        if ($own || count($foreign) > 1) {
            $details[] = 'covers several packages: split it with bin/patches-split';
        }

        return $details;
    }

    private function suggestPackages(string $patchFile, string $packageName, ?string $packageDirectory = null): array
    {
        $paths = array_values(array_filter(array_column($this->parsePatch($patchFile)['sections'], 'old')));
        if (!$paths || ($packageDirectory && $this->containsFiles($packageDirectory, $paths))) {
            return [];
        }
        $matching = [];
        foreach (array_keys($this->lockedPackages) as $candidate) {
            if ($candidate !== $packageName && $this->containsFiles($this->root . '/vendor/' . $candidate, $paths)) {
                $matching[] = $candidate;
            }
        }

        return $matching && count($matching) <= 3
            ? ['registered for ' . $packageName . ', but its files exist in ' . implode(', ', $matching)]
            : [];
    }

    private function containsFiles(string $directory, array $paths): bool
    {
        foreach (self::DEFAULT_LEVELS as $level) {
            $found = 0;
            foreach ($paths as $path) {
                $relativePath = implode('/', array_slice(explode('/', $path), $level));
                $found += $relativePath !== '' && is_file($directory . '/' . $relativePath) ? 1 : 0;
            }
            if ($found === count($paths)) {
                return true;
            }
        }

        return false;
    }

    private function findStaleFiles(array $input): array
    {
        $files = $input['shared'];
        foreach ($input['entries'] as $entry) {
            if ($entry['file']) {
                $content = (string)file_get_contents($this->inputDirectory . '/' . $entry['file']);
                $files[$entry['clean']] = $this->hash($content);
            }
        }
        $stale = [];
        foreach ($files as $path => $hash) {
            $file = str_starts_with($path, '/') ? $path : $this->root . '/' . $path;
            if (!is_file($file)) {
                $stale[] = $path . ' (missing)';
            } elseif ($this->hash((string)file_get_contents($file)) !== $hash) {
                $stale[] = $path . ' (different)';
            }
        }
        if (!$stale) {
            return [];
        }
        $details = array_slice($stale, 0, 5);
        if (count($stale) > 5) {
            $details[] = sprintf('and %d more', count($stale) - 5);
        }

        return [
            ['package' => '', 'label' => '', 'path' => $this->root, 'kind' => '', 'clean' => '']
                + $this->status('container', $details, 0),
        ];
    }

    private function hash(string $content): string
    {
        return sha1('blob ' . strlen($content) . "\0" . $content);
    }

    private function findMerged(string $state, array $patchFiles, array $levels): array
    {
        $merged = [];
        foreach (array_reverse($patchFiles, true) as $index => $patchFile) {
            $reversed = $this->apply($state, $patchFile, $levels, true, 0);
            if ($reversed && !$this->apply($state, $patchFile, $levels, false, 0)) {
                $merged[$index] = true;
                $state = $reversed['directory'];
            }
        }

        return $merged;
    }

    private function testPatch(string $state, string $patchFile, array $levels): array
    {
        $exact = $this->apply($state, $patchFile, $levels, false, 0);
        $reversed = $this->apply($state, $patchFile, $levels, true, 0);
        if (!$exact && $reversed) {
            return [$this->status('merged', ['already applied by an earlier patch in the list']), $state];
        }

        [$converted, $endings] = $exact ? [null, []] : $this->matchLineEndings($state, $patchFile);
        if ($converted !== null) {
            $tested = $this->testConverted($state, $converted, $endings, $levels);
            if ($tested) {
                return $tested;
            }
        }

        $applied = $this->apply($state, $patchFile, $levels, false, null);
        if (!$exact) {
            [$present, $failing] = $this->testSections($state, $patchFile, $levels);
            if ($present) {
                $details = array_map(static fn(string $name): string => 'already upstream: ' . $name, $present);
                foreach ($failing as $name => $messages) {
                    $details[] = 'does not apply: ' . $name . ($messages ? ' (' . implode('; ', $messages) . ')' : '');
                }
                return [$this->status('partial', $details), $applied ? $applied['directory'] : $state];
            }
            if (!$applied) {
                $details = [];
                foreach ($failing as $name => $messages) {
                    $details[] = $name . ($messages ? ': ' . implode('; ', $messages) : '');
                }
                return [$this->status('broken', [...$details, ...$endings]), $state];
            }
        }
        if (!$applied) {
            return [$this->status('broken', ['applies only without fuzz']), $state];
        }

        if ($this->hasNoEffect($state, $applied['directory'])) {
            return [
                $this->status('no-effect', ['changes only whitespace, comments or unused imports']),
                $applied['directory'],
            ];
        }

        [$details, $fuzz] = $this->describeShifts($applied['output']);
        $refreshed = $details && $this->refresh
            ? ['refreshed' => $this->refreshPatch($state, $applied['directory'], $patchFile, $levels)]
            : [];
        if ($reversed) {
            $details[] = 'applies both forward and in reverse: check it by hand';
        }

        return [
            ($details ? $this->status('shifted', $details, $fuzz || $reversed ? 2 : 1) : $this->status('ok'))
                + $refreshed,
            $applied['directory'],
        ];
    }

    private function testConverted(string $state, string $content, array $endings, array $levels): ?array
    {
        $convertedFile = $this->nextPath('line-endings') . '.patch';
        file_put_contents($convertedFile, $content);
        [$result, $next] = $this->testPatch($state, $convertedFile, $levels);
        if ($result['status'] === 'merged') {
            return [$this->status('merged', ['already in the package or in an earlier patch, apart from line endings']), $next];
        }
        if ($result['status'] === 'no-effect') {
            return [$result, $next];
        }
        if (!in_array($result['status'], ['ok', 'shifted'], true)) {
            return null;
        }

        $details = $endings;
        $details[] = 'the patch applies once its line endings match the files: run bin/patches-refresh';
        if ($result['status'] === 'shifted') {
            array_push($details, ...$result['details']);
        }
        $refreshed = $this->refresh ? ['refreshed' => $result['refreshed'] ?? base64_encode($content)] : [];

        return [$this->status('line-endings', $details) + $refreshed, $next];
    }

    private function matchLineEndings(string $state, string $patchFile): array
    {
        $content = (string)file_get_contents($patchFile);
        $sections = $this->parsePatch($patchFile)['sections'];
        $converted = substr($content, 0, strlen($content) - strlen(implode('', array_column($sections, 'content'))));
        $details = [];
        foreach ($sections as $section) {
            $target = $section['hunks'] ? $this->findStagedFile($state, $section['old']) : null;
            if ($target === null) {
                $converted .= $section['content'];
                continue;
            }
            $endings = $this->readLineEndings((string)file_get_contents($target));
            [$sectionContent, $patchKind] = $this->convertSection($section['content'], $endings);
            if ($sectionContent !== $section['content']) {
                $details[] = sprintf(
                    '%s: the file has %s line endings, the patch %s',
                    $section['name'],
                    $endings['kind'],
                    $patchKind
                );
            }
            $converted .= $sectionContent;
        }

        return $converted === $content ? [null, []] : [$converted, $details];
    }

    private function findStagedFile(string $state, ?string $path): ?string
    {
        if ($path === null) {
            return null;
        }
        $parts = explode('/', $path);
        foreach ([0, 1, 2, 4] as $level) {
            $relativePath = implode('/', array_slice($parts, $level));
            if ($relativePath !== '' && !in_array('..', $parts, true) && is_file($state . '/' . $relativePath)) {
                return $state . '/' . $relativePath;
            }
        }

        return null;
    }

    private function readLineEndings(string $text): array
    {
        $lines = [];
        $crlf = 0;
        $lf = 0;
        preg_match_all('/([^\n]*)\n/', $text, $matches);
        foreach ($matches[1] as $line) {
            $hasCr = str_ends_with($line, "\r");
            $lines[$hasCr ? substr($line, 0, -1) : $line][$hasCr ? "\r\n" : "\n"] = true;
            $hasCr ? $crlf++ : $lf++;
        }

        return [
            'lines' => $lines,
            'default' => $crlf > $lf ? "\r\n" : "\n",
            'kind' => $this->describeLineEndings($crlf, $lf),
        ];
    }

    private function describeLineEndings(int $crlf, int $lf): string
    {
        return match (true) {
            $crlf > 0 && $lf > 0 => 'mixed',
            $crlf > 0 => 'CRLF',
            default => 'LF',
        };
    }

    private function convertSection(string $content, array $endings): array
    {
        $lines = preg_split('/(?<=\n)/', $content, -1, PREG_SPLIT_NO_EMPTY);
        $oldLeft = 0;
        $newLeft = 0;
        $last = $endings['default'];
        $crlf = 0;
        $lf = 0;
        foreach ($lines as $index => $line) {
            if ($oldLeft <= 0 && $newLeft <= 0) {
                if (preg_match(self::HUNK_PATTERN, $line, $matches, PREG_UNMATCHED_AS_NULL)) {
                    $oldLeft = (int)($matches[1] ?? 1);
                    $newLeft = (int)($matches[2] ?? 1);
                    $last = $endings['default'];
                }
                continue;
            }
            $marker = $line[0];
            if ($marker === '\\') {
                continue;
            }
            $oldLeft -= $marker !== '+' ? 1 : 0;
            $newLeft -= $marker !== '-' ? 1 : 0;
            if (!str_ends_with($line, "\n") || str_starts_with($lines[$index + 1] ?? '', '\\')) {
                continue;
            }

            $text = substr($line, 0, -1);
            $hasCr = str_ends_with($text, "\r");
            $text = $hasCr ? substr($text, 0, -1) : $text;
            $hasCr ? $crlf++ : $lf++;
            if ($marker !== '+') {
                $known = $endings['lines'][in_array($marker, [' ', '-'], true) ? substr($text, 1) : ''] ?? [];
                $last = count($known) === 1 ? (string)array_key_first($known) : $endings['default'];
            }
            $lines[$index] = $text . $last;
        }

        return [implode('', $lines), $this->describeLineEndings($crlf, $lf)];
    }

    private function refreshPatch(string $before, string $after, string $patchFile, array $levels): ?string
    {
        $sections = $this->parsePatch($patchFile)['sections'];
        $names = array_column($sections, 'name');
        if (count($names) !== count(array_unique($names))) {
            return null;
        }

        $content = (string)file_get_contents($patchFile);
        $refreshed = substr($content, 0, strlen($content) - strlen(implode('', array_column($sections, 'content'))));
        foreach ($sections as $section) {
            $oldFile = $before . '/' . $section['name'];
            $newFile = $after . '/' . $section['name'];
            if (!$section['hunks'] || !is_file($oldFile) || !is_file($newFile)) {
                $refreshed .= $section['content'];
                continue;
            }
            [, $diff] = $this->command(
                ['git', 'diff', '--no-index', '--no-color', '--no-ext-diff', '--unified=3', $oldFile, $newFile],
                false
            );
            $hunksStart = strpos($diff, "\n@@ ");
            if ($hunksStart === false) {
                return null;
            }
            $header = substr($section['content'], 0, strpos("\n" . $section['content'], "\n@@ "));
            $refreshed .= $header
                . $this->keepHunkLabels($section['content'], substr($diff, $hunksStart + 1))
                . $section['tail'];
        }

        $refreshedFile = $this->nextPath('refreshed') . '.patch';
        file_put_contents($refreshedFile, $refreshed);
        $applied = $this->apply($before, $refreshedFile, $levels, false, 0);
        if (!$applied
            || $this->describeShifts($applied['output'])[0]
            || $this->command(['diff', '-r', $after, $applied['directory']], false)[0] !== 0
        ) {
            return null;
        }

        return base64_encode($refreshed);
    }

    private function keepHunkLabels(string $original, string $hunks): string
    {
        $pattern = '/^(@@ [^@]+ @@)(.*)$/m';
        preg_match_all($pattern, $original, $matches);
        $labels = $matches[2];
        if (count($labels) !== preg_match_all($pattern, $hunks)) {
            $labels = [];
        }

        return preg_replace_callback(
            $pattern,
            static function (array $match) use (&$labels): string {
                return $match[1] . array_shift($labels);
            },
            $hunks
        );
    }

    private function testSections(string $state, string $patchFile, array $levels): array
    {
        $present = [];
        $failing = [];
        foreach ($this->parsePatch($patchFile)['sections'] as $section) {
            $sectionFile = $this->nextPath('section') . '.patch';
            file_put_contents($sectionFile, $section['content']);
            if ($this->apply($state, $sectionFile, $levels, false, 0)) {
                continue;
            }
            if ($this->apply($state, $sectionFile, $levels, true, 0)) {
                $present[] = $section['name'];
                continue;
            }
            if (!$this->apply($state, $sectionFile, $levels, false, null)) {
                $failing[$section['name']] = $this->describeFailure($state, $sectionFile, $levels);
            }
        }

        return [$present, $failing];
    }

    private function describeFailure(string $state, string $patchFile, array $levels): array
    {
        foreach ($levels as $level) {
            $attempt = $this->execute($state, $patchFile, $level, false, null);
            if (preg_match("/can't find file to patch|No file to patch/", $attempt['output'])) {
                continue;
            }
            preg_match_all('/^Hunk #\d+ (?:FAILED|ignored) at \d+.*$/m', $attempt['output'], $matches);
            return $matches[0] ?: [trim((string)strrchr("\n" . trim($attempt['output']), "\n"))];
        }

        return ['file not found in the package'];
    }

    private function describeShifts(string $output): array
    {
        $file = '';
        $shifts = [];
        $hasFuzz = false;
        foreach (explode("\n", $output) as $line) {
            if (preg_match("/^(?:patching|checking) file '?(.+?)'?$/", $line, $matches)) {
                $file = $matches[1];
                continue;
            }
            if (!preg_match('/^Hunk #(\d+) succeeded at \d+(?: with fuzz (\d+))?(?: \(offset (-?\d+) lines?\))?/', $line, $matches)) {
                continue;
            }
            $fuzz = (int)($matches[2] ?? 0);
            $offset = (int)($matches[3] ?? 0);
            if (!$fuzz && !$offset) {
                continue;
            }
            $hasFuzz = $hasFuzz || $fuzz;
            $parts = [];
            if ($offset) {
                $parts[] = sprintf('offset %+d', $offset);
            }
            if ($fuzz) {
                $parts[] = 'fuzz ' . $fuzz;
            }
            $shifts[$file][] = '#' . $matches[1] . ' ' . implode(' ', $parts);
        }

        $details = [];
        foreach ($shifts as $name => $hunks) {
            $details[] = $name . ': ' . implode(', ', $hunks);
        }

        return [$details, $hasFuzz];
    }

    private function apply(string $state, string $patchFile, array $levels, bool $reverse, ?int $fuzz): ?array
    {
        foreach ($levels as $level) {
            $attempt = $this->execute($state, $patchFile, $level, $reverse, $fuzz);
            if ($attempt['code'] === 0) {
                return $attempt;
            }
        }

        return null;
    }

    private function execute(string $state, string $patchFile, int $level, bool $reverse, ?int $fuzz): array
    {
        $directory = $this->nextPath('state');
        $this->command(['cp', '-a', $state, $directory]);
        $arguments = ['patch', '-p' . $level, '-N', '-r', '-', '--no-backup-if-mismatch', '-d', $directory];
        if ($reverse) {
            $arguments[] = '-R';
        }
        if ($fuzz !== null) {
            $arguments[] = '-F' . $fuzz;
        }
        $arguments[] = '-i';
        $arguments[] = $patchFile;
        [$code, $output] = $this->command($arguments, false);

        return ['code' => $code, 'output' => $output, 'directory' => $directory];
    }

    private function hasNoEffect(string $before, string $after): bool
    {
        $beforeFiles = $this->listFiles($before);
        $afterFiles = $this->listFiles($after);
        if (array_diff_key($beforeFiles, $afterFiles) || array_diff_key($afterFiles, $beforeFiles)) {
            return false;
        }
        foreach ($beforeFiles as $name => $file) {
            $old = (string)file_get_contents($file);
            $new = (string)file_get_contents($afterFiles[$name]);
            if ($old === $new) {
                continue;
            }
            if (!preg_match('/\.(php|phtml)$/', $name) || $this->normalizeCode($old) !== $this->normalizeCode($new)) {
                return false;
            }
        }

        return true;
    }

    private function normalizeCode(string $code): array
    {
        $tokens = PhpToken::tokenize($code);
        $skipped = $this->findUnusedImports($tokens);
        $normalized = [];
        foreach ($tokens as $index => $token) {
            if (isset($skipped[$index]) || $token->is([T_WHITESPACE, T_COMMENT])) {
                continue;
            }
            $normalized[] = $token->id . ':' . ($token->is([T_OPEN_TAG, T_DOC_COMMENT])
                ? preg_replace('/\s+/', ' ', trim($token->text))
                : $token->text);
        }

        return $normalized;
    }

    private function findUnusedImports(array $tokens): array
    {
        $skipped = [];
        $depth = 0;
        $count = count($tokens);
        for ($index = 0; $index < $count; $index++) {
            $token = $tokens[$index];
            if ($token->is(['{', T_CURLY_OPEN, T_DOLLAR_OPEN_CURLY_BRACES])) {
                $depth++;
            } elseif ($token->is('}')) {
                $depth--;
            }
            if ($depth !== 0 || !$token->is(T_USE)) {
                continue;
            }

            $end = $index;
            $statement = '';
            while ($end < $count && !$tokens[$end]->is(';')) {
                $statement .= $tokens[$end]->is(T_COMMENT) ? '' : $tokens[$end]->text;
                $end++;
            }
            $pattern = '/^use\s+(?:(?:function|const)\s+)?[\w\\\\]*?(\w+)(?:\s+as\s+(\w+))?\s*$/i';
            if ($end === $count || !preg_match($pattern, $statement, $matches)) {
                continue;
            }

            $rest = '';
            foreach ($tokens as $position => $other) {
                $rest .= $position < $index || $position > $end ? $other->text : ' ';
            }
            if (!preg_match('/\b' . preg_quote($matches[2] ?? $matches[1], '/') . '\b/i', $rest)) {
                $skipped += array_fill($index, $end - $index + 1, true);
            }
            $index = $end;
        }

        return $skipped;
    }

    private function parsePatch(string $patchFile): array
    {
        $sections = [];
        $paths = [];
        $current = null;
        $oldLeft = 0;
        $newLeft = 0;
        foreach (file($patchFile) ?: [] as $line) {
            if ($oldLeft > 0 || $newLeft > 0) {
                $marker = $line[0];
                $oldLeft -= $marker !== '+' && $marker !== '\\' ? 1 : 0;
                $newLeft -= $marker !== '-' && $marker !== '\\' ? 1 : 0;
                $sections[$current]['content'] .= $line;
                continue;
            }

            $isGitHeader = str_starts_with($line, 'diff --git ');
            $isPlainHeader = str_starts_with($line, '--- ')
                && ($current === null || !$sections[$current]['git'] || $sections[$current]['hunks']);
            if ($isGitHeader || $isPlainHeader) {
                $sections[] = ['name' => '', 'old' => null, 'content' => '', 'tail' => '', 'git' => $isGitHeader, 'hunks' => false];
                $current = array_key_last($sections);
            }
            if ($current === null) {
                continue;
            }
            $sections[$current]['content'] .= $line;

            if (preg_match(self::HUNK_PATTERN, $line, $matches, PREG_UNMATCHED_AS_NULL)) {
                $oldLeft = (int)($matches[1] ?? 1);
                $newLeft = (int)($matches[2] ?? 1);
                $sections[$current]['hunks'] = true;
                continue;
            }
            if ($sections[$current]['hunks'] && !str_starts_with($line, '\\')) {
                $sections[$current]['tail'] .= $line;
            }
            $linePaths = [];
            if (preg_match('#^diff --git (a/\S+) (b/\S+)#', $line, $matches)) {
                $linePaths = [$matches[1], $matches[2]];
            } elseif (preg_match('/^(?:---|\+\+\+) ([^\t\r\n]+)/', $line, $matches)) {
                $linePaths = [$matches[1]];
            } elseif (preg_match('/^(?:rename|copy) (?:from|to) ([^\r\n]+)/', $line, $matches)) {
                $linePaths = ['a/' . $matches[1]];
            }
            if (preg_match('/^(?:--- |rename from |copy from )([^\t\r\n]+)/', $line, $matches)
                && $matches[1] !== '/dev/null'
            ) {
                $sections[$current]['old'] = str_starts_with($line, '--- ') ? $matches[1] : 'a/' . $matches[1];
            }
            foreach ($linePaths as $path) {
                if ($path !== '/dev/null') {
                    $paths[$path] = true;
                    $sections[$current]['name'] = preg_replace('#^([ab]/)?(vendor/[^/]+/[^/]+/)?#', '', $path);
                }
            }
        }

        return ['sections' => $sections, 'paths' => array_keys($paths)];
    }

    private function stagePackage(string $packageDirectory, array $patchFiles): string
    {
        $directory = $this->nextPath('state');
        $this->makeDirectory($directory);
        foreach ($patchFiles as $patchFile) {
            foreach ($this->parsePatch($patchFile)['paths'] as $path) {
                $parts = explode('/', $path);
                foreach ([0, 1, 2, 4] as $level) {
                    $relativePath = implode('/', array_slice($parts, $level));
                    if ($relativePath === ''
                        || in_array('..', $parts, true)
                        || !is_file($packageDirectory . '/' . $relativePath)
                    ) {
                        continue;
                    }
                    $this->makeDirectory(dirname($directory . '/' . $relativePath));
                    copy($packageDirectory . '/' . $relativePath, $directory . '/' . $relativePath);
                }
            }
        }

        return $directory;
    }

    private function fetchPackages(array $packages): array
    {
        $directories = [];
        $absent = [];
        foreach ($packages as $name => $package) {
            $dist = $package['dist'] ?? $package['source'] ?? [];
            $hash = substr(sha1(json_encode([$dist['url'] ?? '', $dist['reference'] ?? '', $dist['shasum'] ?? ''])), 0, 12);
            $directories[$name] = sprintf(
                '%s/%s/%s-%s',
                $this->cacheDirectory,
                $name,
                preg_replace('/[^\w.-]/', '_', $package['version']),
                $hash
            );
            if (!is_dir($directories[$name])) {
                $absent[$name] = $package;
            }
        }
        if (!$absent) {
            return $directories;
        }

        fwrite(STDERR, sprintf("Fetching clean code of %d package(s)...\n", count($absent)));
        $project = $this->nextPath('project');
        $this->makeDirectory($project);
        if (is_dir($this->root . '/lib')) {
            symlink($this->root . '/lib', $project . '/lib');
        }
        $requirements = [];
        $lockedPackages = [];
        foreach ($absent as $name => $package) {
            $requirements[$name] = $package['version'];
            unset(
                $package['require'],
                $package['require-dev'],
                $package['conflict'],
                $package['replace'],
                $package['provide'],
                $package['bin']
            );
            $lockedPackages[] = $package;
        }
        $this->writeJson($project . '/composer.json', [
            'name' => 'patches/pristine',
            'version' => '1.0.0',
            'require' => $requirements,
            'repositories' => [['packagist.org' => false]],
            'minimum-stability' => 'dev',
            'config' => ['allow-plugins' => false, 'preferred-install' => 'dist'],
        ]);
        $this->writeJson($project . '/composer.lock', [
            'content-hash' => '',
            'packages' => $lockedPackages,
            'packages-dev' => [],
            'aliases' => [],
            'minimum-stability' => 'dev',
            'stability-flags' => new stdClass(),
            'prefer-stable' => false,
            'prefer-lowest' => false,
            'platform' => new stdClass(),
            'platform-dev' => new stdClass(),
        ]);

        if (is_file($this->root . '/auth.json')) {
            putenv('COMPOSER_AUTH=' . file_get_contents($this->root . '/auth.json'));
        }
        $this->command([
            'composer', 'install', '--working-dir=' . $project, '--no-plugins', '--no-scripts', '--no-autoloader',
            '--no-interaction', '--no-progress', '--ignore-platform-reqs',
        ]);
        foreach (array_keys($absent) as $name) {
            $source = $project . '/vendor/' . $name;
            if (!is_dir($source)) {
                throw new RuntimeException('Package was not downloaded: ' . $name);
            }
            $packageCache = dirname($directories[$name]);
            $this->command(['rm', '-rf', $packageCache]);
            $this->makeDirectory($packageCache);
            rename($source, $directories[$name]);
        }

        return $directories;
    }

    private function listFiles(string $directory): array
    {
        if (!is_dir($directory)) {
            return [];
        }
        $files = [];
        $iterator = new RecursiveIteratorIterator(
            new RecursiveDirectoryIterator($directory, FilesystemIterator::SKIP_DOTS)
        );
        foreach ($iterator as $file) {
            $files[substr($file->getPathname(), strlen($directory) + 1)] = $file->getPathname();
        }
        ksort($files);

        return $files;
    }

    private function getLevels(string $packageName): array
    {
        $level = $this->levels[$packageName] ?? null;

        return $level === null ? self::DEFAULT_LEVELS : [(int)ltrim((string)$level, '-p')];
    }

    private function status(string $status, array $details = [], ?int $rank = null): array
    {
        return ['status' => $status, 'details' => $details, 'rank' => $rank ?? ($status === 'ok' ? 0 : 3)];
    }

    private function nextPath(string $type): string
    {
        return $this->workDirectory . '/' . $type . '-' . ++$this->counter;
    }

    private function makeDirectory(string $directory): void
    {
        if (!is_dir($directory) && !mkdir($directory, 0700, true) && !is_dir($directory)) {
            throw new RuntimeException('Cannot create directory: ' . $directory);
        }
    }

    private function readJson(string $file): array
    {
        return json_decode((string)file_get_contents($file), true, 512, JSON_THROW_ON_ERROR);
    }

    private function writeJson(string $file, array $data): void
    {
        file_put_contents($file, json_encode($data, JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES));
    }

    private function command(array $arguments, bool $mustSucceed = true): array
    {
        $process = proc_open(
            $arguments,
            [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['redirect', 1]],
            $pipes
        );
        if ($process === false) {
            throw new RuntimeException('Cannot run ' . $arguments[0]);
        }
        $output = (string)stream_get_contents($pipes[1]);
        fclose($pipes[1]);
        $code = proc_close($process);
        if ($mustSucceed && $code !== 0) {
            throw new RuntimeException($arguments[0] . ' failed: ' . trim($output));
        }

        return [$code, $output];
    }

    private function cleanUp(): void
    {
        $this->command(['rm', '-rf', $this->workDirectory], false);
    }
}

$options = ['root' => '', 'refresh' => '', 'exclude' => []];
foreach (array_slice($argv, 1) as $argument) {
    if (!preg_match('/^--([a-z-]+)=(.*)$/s', $argument, $matches) || !isset($options[$matches[1]])) {
        fwrite(STDERR, 'Unknown option: ' . $argument . "\n");
        exit(1);
    }
    if ($matches[1] === 'exclude') {
        $options['exclude'][] = $matches[2];
    } else {
        $options[$matches[1]] = $matches[2];
    }
}

try {
    $engine = new PatchesEngine(
        $options['root'],
        __DIR__,
        $options['exclude'],
        $options['refresh'] === '1'
    );
    echo json_encode($engine->run(), JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES), "\n";
} catch (Throwable $exception) {
    fwrite(STDERR, 'Error: ' . $exception->getMessage() . "\n");
    exit(1);
}
