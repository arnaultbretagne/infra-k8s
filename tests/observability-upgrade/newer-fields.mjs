// Fields of live monitoring.coreos.com objects that a set of CRDs does not declare: what the API server would prune
// from them once those CRDs are installed. Run before going back to older CRDs (README.md, Rollback): nothing in
// `spec` may be reported.
//
//   node newer-fields.mjs CRDS.jsonl < OBJECTS.json
//
// CRDS.jsonl: one CustomResourceDefinition per line, as JSON (`helm template ... | yq -o=json -I=0 'select(.kind ==
// "CustomResourceDefinition")'`). OBJECTS.json: a `kubectl get ... -o json` List. Prints one line per undeclared field;
// exits 1 when one is in `spec`, 0 otherwise. Undeclared fields in `status` are listed, not counted: the operator
// owns status and rewrites it. No dependency.
import { readFileSync } from 'node:fs';

const [crdsFile] = process.argv.slice(2);
if (!crdsFile) {
  console.error('usage: node newer-fields.mjs CRDS.jsonl < OBJECTS.json');
  process.exit(2);
}
const schemas = new Map(); // "group/version/Kind" -> openAPIV3Schema
for (const line of readFileSync(crdsFile, 'utf8').split('\n')) {
  if (!line.trim()) continue;
  const crd = JSON.parse(line);
  for (const v of crd.spec.versions) {
    schemas.set(`${crd.spec.group}/${v.name}/${crd.spec.names.kind}`, v.schema.openAPIV3Schema);
  }
}

const undeclared = [];
const walk = (value, schema, path) => {
  if (!schema || value === null || typeof value !== 'object') return;
  if (schema['x-kubernetes-preserve-unknown-fields']) return;
  if (Array.isArray(value)) {
    value.forEach((item, i) => walk(item, schema.items, `${path}[${i}]`));
    return;
  }
  const props = schema.properties;
  for (const [key, child] of Object.entries(value)) {
    if (props && key in props) walk(child, props[key], `${path}.${key}`);
    else if (schema.additionalProperties && typeof schema.additionalProperties === 'object') {
      walk(child, schema.additionalProperties, `${path}.${key}`);
    } else if (props || schema.additionalProperties === false) undeclared.push(`${path}.${key}`);
  }
};

const list = JSON.parse(readFileSync(0, 'utf8'));
let inSpec = 0;
let checked = 0;
for (const obj of list.items ?? []) {
  const [group, version] = obj.apiVersion.split('/');
  const schema = schemas.get(`${group}/${version}/${obj.kind}`);
  const id = `${obj.kind} ${obj.metadata.namespace ?? '-'}/${obj.metadata.name}`;
  if (!schema) {
    console.log(`${id}: no schema for ${obj.apiVersion} ${obj.kind} in ${crdsFile}`);
    inSpec++;
    continue;
  }
  checked++;
  for (const part of ['spec', 'status']) {
    undeclared.length = 0;
    walk(obj[part], schema.properties?.[part], part);
    for (const p of undeclared) console.log(`${id}: ${p}${part === 'status' ? ' (status, not counted)' : ''}`);
    if (part === 'spec') inSpec += undeclared.length;
  }
}
console.log(`${checked} objects checked, ${inSpec} undeclared spec field(s)`);
process.exit(inSpec > 0 ? 1 : 0);
