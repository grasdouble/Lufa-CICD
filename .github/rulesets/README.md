# Branch rulesets

[`main.yml`](main.yml) defines the branch ruleset for `grasdouble/Lufa-CICD`. Committing or pushing the file does not apply it to GitHub. Changes made through the API or **Settings → Rules → Rulesets** take effect immediately.

## Compare with GitHub

Run these commands from the repository root in Bash. You need Ruby, `jq`, and an authenticated GitHub CLI. Applying changes requires repository administration write access.

```bash
repo=grasdouble/Lufa-CICD
ruleset_id=$(gh api "repos/$repo/rulesets?includes_parents=false" \
  --jq '.[] | select(.name == "main" and .target == "branch") | .id')
desired=$(ruby -rjson -ryaml -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))))' \
  .github/rulesets/main.yml)
```

If the lookup succeeded and returned an ID, compare the live configuration with the YAML:

```bash
live=$(gh api "repos/$repo/rulesets/$ruleset_id") &&
  diff -u \
    <(jq -S '{name, target, enforcement, bypass_actors, conditions, rules}' <<< "$live") \
    <(jq -S . <<< "$desired")
```

GitHub can return settings that the YAML does not declare, such as **Require extra approval for unattributed changes**. If all declared values already match, there is nothing to apply. If a change is needed, review the live-only settings before sending a `PUT`: do not assume omitted settings will be preserved. To change only the intended settings without replacing the configuration, edit the existing ruleset in GitHub and leave the other settings untouched.

## Apply and verify

If the YAML contains the full configuration you intend to apply, update the existing ruleset by ID:

```bash
printf '%s\n' "$desired" | gh api --method PUT "repos/$repo/rulesets/$ruleset_id" --input -
```

Only if the lookup succeeded and returned no ID, create the ruleset instead:

```bash
printf '%s\n' "$desired" | gh api --method POST "repos/$repo/rulesets" --input -
```

After applying, rerun the lookup and comparison or open [Settings → Rules → Rulesets](https://github.com/grasdouble/Lufa-CICD/settings/rules) to confirm that `main` is active and the intended protections are in place.
