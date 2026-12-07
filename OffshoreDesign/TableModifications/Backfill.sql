-- Sample rows (status, timeline, photos)
SELECT c.source,
       SUM(CASE WHEN owner.id IS NOT NULL THEN 1 ELSE 0 END) AS assignable,
       SUM(CASE WHEN owner.id IS NULL THEN 1 ELSE 0 END) AS noOwner
FROM (
    SELECT 'SAMPLE STATUS' AS source, designId, createdAt AS at FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE
    WHERE po IS NULL AND quoteRequest = 0 AND sampleRequestId IS NULL AND designId IS NOT NULL
    UNION ALL
    SELECT 'SAMPLE TIMELINE', designId, createdAt FROM dbo.OFFSHORE_DESIGN_TIMELINE
    WHERE po IS NULL AND quoteRequest = 0 AND sampleRequestId IS NULL AND designId IS NOT NULL
    UNION ALL
    SELECT 'SAMPLE PHOTO', designId, uploadedAt FROM dbo.OFFSHORE_DESIGN_VENDOR_FILES
    WHERE [type] = 'SAMPLE_IMAGE' AND sampleRequestId IS NULL AND designId IS NOT NULL
) c
OUTER APPLY (
    SELECT TOP (1) r.id FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST r
    WHERE r.designId = c.designId AND r.createdAt <= c.at
    ORDER BY r.createdAt DESC, r.id DESC
) owner
GROUP BY c.source

UNION ALL

-- Quote rows: assignable only when one vendor had Quote Requests for the design by then
SELECT c.source,
       SUM(CASE WHEN owner.quoteRequestId IS NOT NULL AND vendors.vendorCount = 1 THEN 1 ELSE 0 END),
       SUM(CASE WHEN owner.quoteRequestId IS NULL THEN 1 ELSE 0 END)
FROM (
    SELECT 'QUOTE STATUS' AS source, designId, createdAt AS at FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE
    WHERE po IS NULL AND quoteRequest = 1 AND quoteRequestId IS NULL AND designId IS NOT NULL
    UNION ALL
    SELECT 'QUOTE TIMELINE', designId, createdAt FROM dbo.OFFSHORE_DESIGN_TIMELINE
    WHERE po IS NULL AND quoteRequest = 1 AND quoteRequestId IS NULL AND designId IS NOT NULL
) c
OUTER APPLY (
    SELECT TOP (1) q.quoteRequestId FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
    WHERE q.designId = c.designId AND q.createdAt <= c.at
    ORDER BY q.createdAt DESC, q.quoteRequestId DESC
) owner
OUTER APPLY (
    SELECT COUNT(DISTINCT LTRIM(RTRIM(q.vendor))) AS vendorCount FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
    WHERE q.designId = c.designId AND q.createdAt <= c.at
) vendors
GROUP BY c.source;

-- ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ DRY RUN QUERY ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ 

SELECT c.source, c.id, c.designId, c.at, c.detail,
       CASE WHEN owner.quoteRequestId IS NULL THEN 'NO QUOTE REQUEST YET' ELSE 'SEVERAL VENDORS' END AS reason,
       vendors.vendorCount
FROM (
    SELECT 'STATUS' AS source, id, designId, createdAt AS at, CAST([status] AS NVARCHAR(200)) AS detail
    FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE
    WHERE po IS NULL AND quoteRequest = 1 AND quoteRequestId IS NULL AND designId IS NOT NULL
    UNION ALL
    SELECT 'TIMELINE', id, designId, createdAt, LEFT([message], 120)
    FROM dbo.OFFSHORE_DESIGN_TIMELINE
    WHERE po IS NULL AND quoteRequest = 1 AND quoteRequestId IS NULL AND designId IS NOT NULL
) c
OUTER APPLY (SELECT TOP (1) q.quoteRequestId FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
             WHERE q.designId = c.designId AND q.createdAt <= c.at
             ORDER BY q.createdAt DESC, q.quoteRequestId DESC) owner
OUTER APPLY (SELECT COUNT(DISTINCT LTRIM(RTRIM(q.vendor))) AS vendorCount FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
             WHERE q.designId = c.designId AND q.createdAt <= c.at) vendors
WHERE owner.quoteRequestId IS NULL OR vendors.vendorCount > 1
ORDER BY reason, c.designId, c.at;

-- ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ DRY RUN QUERY 2 ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ 

-- ================================================================================================================================================================
-- ====================================================================== STEP 1 ==================================================================================
-- ================================================================================================================================================================

SET XACT_ABORT ON;
BEGIN TRANSACTION;

-- ---------- Sample ----------
UPDATE st SET st.sampleRequestId = owner.id
FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE st
CROSS APPLY (SELECT TOP (1) r.id FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST r
             WHERE r.designId = st.designId AND r.createdAt <= st.createdAt
             ORDER BY r.createdAt DESC, r.id DESC) owner
WHERE st.po IS NULL AND st.quoteRequest = 0 AND st.sampleRequestId IS NULL;
SELECT @@ROWCOUNT AS sampleStatusUpdated;

UPDATE t SET t.sampleRequestId = owner.id
FROM dbo.OFFSHORE_DESIGN_TIMELINE t
CROSS APPLY (SELECT TOP (1) r.id FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST r
             WHERE r.designId = t.designId AND r.createdAt <= t.createdAt
             ORDER BY r.createdAt DESC, r.id DESC) owner
WHERE t.po IS NULL AND t.quoteRequest = 0 AND t.sampleRequestId IS NULL;
SELECT @@ROWCOUNT AS sampleTimelineUpdated;

-- Photos: the owner must also be the photo's vendor
UPDATE f SET f.sampleRequestId = owner.id
FROM dbo.OFFSHORE_DESIGN_VENDOR_FILES f
CROSS APPLY (SELECT TOP (1) r.id, r.vendor FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST r
             WHERE r.designId = f.designId AND r.createdAt <= f.uploadedAt
             ORDER BY r.createdAt DESC, r.id DESC) owner
WHERE f.[type] = 'SAMPLE_IMAGE' AND f.sampleRequestId IS NULL
  AND LTRIM(RTRIM(owner.vendor)) = LTRIM(RTRIM(f.vendor));
SELECT @@ROWCOUNT AS samplePhotosUpdated;

-- Attachments inherit their timeline row's request (sample timeline rows only)
UPDATE f SET f.sampleRequestId = t.sampleRequestId
FROM dbo.OFFSHORE_DESIGN_VENDOR_FILES f
JOIN dbo.OFFSHORE_DESIGN_TIMELINE t ON t.id = f.timelineId
WHERE f.[type] = 'SUPPORT_FILE' AND f.sampleRequestId IS NULL AND t.sampleRequestId IS NOT NULL;
SELECT @@ROWCOUNT AS sampleAttachmentsUpdated;

-- Quote (rule A), allowing for the Quote Request's createdAt landing up to 1 second after its own first row
UPDATE st SET st.quoteRequestId = owner.quoteRequestId
FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE st
CROSS APPLY (SELECT TOP (1) q.quoteRequestId FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
             WHERE q.designId = st.designId AND q.createdAt <= DATEADD(SECOND, 1, st.createdAt)
             ORDER BY q.createdAt DESC, q.quoteRequestId DESC) owner
WHERE st.po IS NULL AND st.quoteRequest = 1 AND st.quoteRequestId IS NULL
  AND (SELECT COUNT(DISTINCT LTRIM(RTRIM(q.vendor))) FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
       WHERE q.designId = st.designId AND q.createdAt <= DATEADD(SECOND, 1, st.createdAt)) = 1;
SELECT @@ROWCOUNT AS quoteStatusUpdated;

UPDATE t SET t.quoteRequestId = owner.quoteRequestId
FROM dbo.OFFSHORE_DESIGN_TIMELINE t
CROSS APPLY (SELECT TOP (1) q.quoteRequestId FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
             WHERE q.designId = t.designId AND q.createdAt <= DATEADD(SECOND, 1, t.createdAt)
             ORDER BY q.createdAt DESC, q.quoteRequestId DESC) owner
WHERE t.po IS NULL AND t.quoteRequest = 1 AND t.quoteRequestId IS NULL
  AND (SELECT COUNT(DISTINCT LTRIM(RTRIM(q.vendor))) FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q
       WHERE q.designId = t.designId AND q.createdAt <= DATEADD(SECOND, 1, t.createdAt)) = 1;
SELECT @@ROWCOUNT AS quoteTimelineUpdated;

-- Run the checks in section 3 here, then:
-- COMMIT;   if they all pass
-- ROLLBACK; otherwise

-- ================================================================================================================================================================
-- ====================================================================== STEP 2 ==================================================================================
-- ================================================================================================================================================================

-- a) Query 2: owned sample rows the old window would give to a different request. Expect 0 rows.
SELECT 'STATUS' AS source, r.id, r.designId, r.sampleRequestId, w.id AS windowOwnerId
FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE r
OUTER APPLY (SELECT TOP (1) q.id FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST q
             WHERE q.designId = r.designId AND q.createdAt <= r.createdAt
             ORDER BY q.createdAt DESC, q.id DESC) w
WHERE r.sampleRequestId IS NOT NULL AND (w.id IS NULL OR w.id <> r.sampleRequestId)
UNION ALL
SELECT 'TIMELINE', r.id, r.designId, r.sampleRequestId, w.id
FROM dbo.OFFSHORE_DESIGN_TIMELINE r
OUTER APPLY (SELECT TOP (1) q.id FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST q
             WHERE q.designId = r.designId AND q.createdAt <= r.createdAt
             ORDER BY q.createdAt DESC, q.id DESC) w
WHERE r.sampleRequestId IS NOT NULL AND (w.id IS NULL OR w.id <> r.sampleRequestId);

-- b) Quote sanity check: timeline messages that name a vendor other than their assigned Quote Request's.
--    Expect 0 rows.
SELECT t.id, t.designId, t.quoteRequestId, q.vendor AS assignedVendor, LEFT(t.[message], 120) AS detail
FROM dbo.OFFSHORE_DESIGN_TIMELINE t
JOIN dbo.OFFSHORE_DESIGN_QUOTE_REQUEST q ON q.quoteRequestId = t.quoteRequestId
WHERE t.po IS NULL AND t.quoteRequest = 1
  AND t.[message] LIKE '%vendor [0-9][0-9][0-9][0-9][0-9]%'
  AND t.[message] NOT LIKE '%vendor ' + LTRIM(RTRIM(q.vendor)) + '%';

-- c) What is still unowned after the backfill (expect only the 3 known sample rows, plus Quote rows
--    on designs quoted by more than one vendor)
SELECT 'SAMPLE' AS kind, COUNT(*) AS stillNull FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE
WHERE po IS NULL AND quoteRequest = 0 AND sampleRequestId IS NULL
UNION ALL
SELECT 'QUOTE', COUNT(*) FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE
WHERE po IS NULL AND quoteRequest = 1 AND quoteRequestId IS NULL;

SELECT @@TRANCOUNT AS openTransactions;   -- 0