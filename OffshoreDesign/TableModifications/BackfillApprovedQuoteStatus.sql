-- Quote Request status: 0 Pending, 1 Approved, 2 Pending Update, 98 Retired, 99 Cancelled.
-- Approved-quote lookups now require status = 1. Older approvals only set approvedAt, so mark them Approved.
-- Run BEFORE deploying the code. Safe for old code (it treats 0 and 1 alike). Preview first.

-- 1) Preview: approved rows still at status 0/NULL, and any design/vendor with more than one.
SELECT quoteRequestId, vendor, designId, approvedAt, [status]
FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST
WHERE approvedAt IS NOT NULL AND ISNULL([status], 0) = 0
ORDER BY vendor, designId, approvedAt;

SELECT vendor, designId, COUNT(*) AS activeCount
FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST
WHERE ISNULL([status], 0) IN (0, 1) AND approvedAt IS NOT NULL
GROUP BY vendor, designId
HAVING COUNT(*) > 1; -- must return no rows (unique index UX_OFFSHORE_DESIGN_QUOTE_REQUEST_ACTIVE)

-- 2) Backfill
UPDATE dbo.OFFSHORE_DESIGN_QUOTE_REQUEST
SET [status] = 1
WHERE approvedAt IS NOT NULL AND ISNULL([status], 0) = 0;
