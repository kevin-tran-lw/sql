-- Quote revisions now pair with their PO issues through quoteRequestRevisionId (set by the vendor portal on the
-- Outdated Quote issue row in OFFSHORE_DESIGN_TIMELINE and on the PO's REJECTED row in OFFSHORE_DESIGN_STATUS_TIMELINE).
-- Pending revisions (status 2) created before that change have no value, so approve and reject find no PO issue.
-- The vendor portal wrote the revision and its issue rows with the same @TIMESTAMP, so they are matched on design,
-- vendor (through the PO header) and createdAt within 4 ms (column precision differences). Preview first.

-- 1) Preview: pending revisions and the rows that would be linked.
SELECT revision.quoteRequestId, revision.designId, revision.vendor, issue.id AS issueId, issue.po
FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST revision
JOIN dbo.OFFSHORE_DESIGN_TIMELINE issue
	ON issue.designId = revision.designId
	AND issue.po IS NOT NULL
	AND issue.quoteRequestRevisionId IS NULL
	AND ABS(DATEDIFF(MILLISECOND, issue.createdAt, revision.createdAt)) <= 4
JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR hdr ON hdr.po = issue.po AND hdr.vendor = revision.vendor
WHERE revision.[status] = 2 AND revision.approvedAt IS NULL
ORDER BY revision.quoteRequestId, issue.po;

-- Pending revisions that match nothing (reject and resubmit these instead). Must be reviewed by hand.
SELECT revision.quoteRequestId, revision.designId, revision.vendor
FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST revision
WHERE revision.[status] = 2 AND revision.approvedAt IS NULL
	AND NOT EXISTS (
		SELECT 1 FROM dbo.OFFSHORE_DESIGN_TIMELINE issue
		WHERE issue.quoteRequestRevisionId = revision.quoteRequestId
			OR (issue.designId = revision.designId AND issue.po IS NOT NULL AND issue.quoteRequestRevisionId IS NULL
				AND ABS(DATEDIFF(MILLISECOND, issue.createdAt, revision.createdAt)) <= 4)
	);

-- 2) Backfill (one transaction)
BEGIN TRANSACTION;

UPDATE issue
SET issue.quoteRequestRevisionId = revision.quoteRequestId
FROM dbo.OFFSHORE_DESIGN_TIMELINE issue
JOIN dbo.OFFSHORE_DESIGN_QUOTE_REQUEST revision
	ON issue.designId = revision.designId
	AND ABS(DATEDIFF(MILLISECOND, issue.createdAt, revision.createdAt)) <= 4
JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR hdr ON hdr.po = issue.po AND hdr.vendor = revision.vendor
WHERE revision.[status] = 2 AND revision.approvedAt IS NULL
	AND issue.po IS NOT NULL
	AND issue.quoteRequestRevisionId IS NULL;

UPDATE statusRow
SET statusRow.quoteRequestRevisionId = revision.quoteRequestId
FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE statusRow
JOIN dbo.OFFSHORE_DESIGN_QUOTE_REQUEST revision
	ON statusRow.designId = revision.designId
	AND ABS(DATEDIFF(MILLISECOND, statusRow.createdAt, revision.createdAt)) <= 4
JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR hdr ON hdr.po = statusRow.po AND hdr.vendor = revision.vendor
WHERE revision.[status] = 2 AND revision.approvedAt IS NULL
	AND statusRow.po IS NOT NULL
	AND LTRIM(RTRIM(statusRow.[status])) = 'REJECTED'
	AND statusRow.quoteRequestRevisionId IS NULL;

-- Check the counts above match the preview, then COMMIT (or ROLLBACK).
-- COMMIT;
