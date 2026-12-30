// Form path: find the uploaded resume, check it, and expose it as binary "data"
// for the Extract from File node. One item in, one item out.
const MAX_BYTES = 5 * 1024 * 1024;
const item = $input.item;
const bin = item.binary || {};
const key = Object.keys(bin)[0];
const file = key ? bin[key] : null;
const mime = String(file?.mimeType || '').toLowerCase();
const name = String(file?.fileName || '');
let size = Number(file?.fileSize);
if (!Number.isFinite(size)) {
  // fileSize can be a human string ("120 kB") depending on the storage mode
  const m = String(file?.fileSize || '').match(/([\d.]+)\s*(B|kB|KB|MB)/);
  size = m ? Number(m[1]) * ({ B: 1, kB: 1024, KB: 1024, MB: 1024 * 1024 }[m[2]]) : 0;
}
const isPdf = !!file && (mime === 'application/pdf' || /\.pdf$/i.test(name));
const tooBig = size > MAX_BYTES;
const f = item.json;
return {
  json: {
    candidate_name: f.full_name ?? f['Full name'] ?? '',
    email: f.email ?? f['Email'] ?? '',
    job_code: f.job_code ?? '',
    consent: (c => Array.isArray(c) ? c.length > 0 : c === true || c === 'true')(f.consent ?? f['Privacy']),
    file_ok: isPdf && !tooBig,
    file_problem: !file ? 'No file was uploaded.' : !isPdf ? 'Please upload your CV as a PDF.' : tooBig ? 'The PDF is larger than 5 MB.' : '',
    file_name: name,
  },
  binary: isPdf ? { data: file } : {},
};
