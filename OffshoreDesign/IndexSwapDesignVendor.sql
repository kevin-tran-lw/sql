/*
    Design/vendor Sample Request migration, phase 2: allow one non-cancelled Sample Request per
    design AND vendor (previously one per design).

    Release order (drop the old index BEFORE deploying the phase 2 code):
      1. Section 1 (checks) and Section 2 (create the new index). With both indexes in place the old,
         stricter one still applies, so behaviour does not change yet.
      2. Section 3 (drop the old design-only index). The phase 1 code still checks for an active request
         by design only, so behaviour still does not change.
      3. Deploy the phase 2 code and run CREATE OR ALTER for RequestSampleQuote and
         CheckOffShoreDesignOrder3. From here a design can have one active Sample Request per vendor.
         (Doing this before step 2 would let the new design/vendor checks attempt a second vendor's
         insert that the old index rejects, failing the whole order or art approval.)
    Section 4 is the rollback: re-apply the phase 1 code and procedures first, then restore the old
    index. It only works while no design has active requests at two vendors.

    Run in a session with QUOTED_IDENTIFIER and ANSI_NULLS ON (filtered indexes require them).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;

-- ============================ 1. Checks (read only) ============================

-- 1a. The current unique indexes on the table. Confirm UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE is
--     (designId) WHERE cancelledAt IS NULL before dropping it in Section 3.
SELECT i.name, i.is_unique, i.filter_definition, c.name AS keyColumn, ic.key_ordinal
FROM sys.indexes i
JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
WHERE i.object_id = OBJECT_ID('dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST') AND i.is_unique = 1
ORDER BY i.name, ic.key_ordinal;

-- 1b. Design/vendor pairs with more than one non-cancelled request. Must return no rows, or the new
--     index cannot be created.
SELECT designId, vendor, COUNT(*) AS activeRequests
FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST
WHERE cancelledAt IS NULL
GROUP BY designId, vendor
HAVING COUNT(*) > 1;

-- 1c. Non-cancelled requests with a missing or blank vendor. Should return no rows; NULL vendors are
--     not treated as duplicates of each other by the index, so investigate any that appear.
SELECT id, designId, vendor, createdAt
FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST
WHERE cancelledAt IS NULL AND NULLIF(LTRIM(RTRIM(vendor)), '') IS NULL;

-- ============================ 2. Create the design/vendor index ============================

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID('dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST')
        AND name = 'UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR'
)
    CREATE UNIQUE NONCLUSTERED INDEX UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR
    ON dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST (designId, vendor)
    WHERE cancelledAt IS NULL;

-- ============================ 3. Drop the design-only index (after the code release) ============================


IF EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID('dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST')
        AND name = 'UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE'
)
    DROP INDEX UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE ON dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST;


-- ============================ 4. Rollback ============================

/*
-- 4a. Designs that already have active requests at more than one vendor. The old index cannot be
--     recreated while any exist: cancel or resolve one request of each pair first.
SELECT designId, COUNT(*) AS activeRequests, MIN(vendor) AS firstVendor, MAX(vendor) AS lastVendor
FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST
WHERE cancelledAt IS NULL
GROUP BY designId
HAVING COUNT(*) > 1;

-- 4b. Restore the design-only rule, then drop the design/vendor index.
CREATE UNIQUE NONCLUSTERED INDEX UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE
ON dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST (designId)
WHERE cancelledAt IS NULL;

DROP INDEX UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR ON dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST;

-- Then re-apply the phase 1 versions of RequestSampleQuote and CheckOffShoreDesignOrder3.
*/
