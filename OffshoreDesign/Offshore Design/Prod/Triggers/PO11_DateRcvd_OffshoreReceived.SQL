USE CRCDATA;
GO

-- =======================================================================================
-- ================================ Disable Trigger ======================================
-- =======================================================================================

-- DISABLE TRIGGER dbo.trg_PO11_DateRcvd_OffshoreReceived ON dbo.PO11;
-- ENABLE TRIGGER ... ON dbo.PO11; to turn it back on

-- =======================================================================================
-- =======================================================================================
-- =======================================================================================

CREATE OR ALTER TRIGGER dbo.trg_PO11_DateRcvd_OffshoreReceived
ON dbo.PO11
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT UPDATE(DATE_RCVD) RETURN;

    DECLARE @actor VARCHAR(50) = 'System';

    -- Lines whose DATE_RCVD just went from empty to a value
    SELECT DISTINCT
        i.PO_NUMB AS po,
        i.ITEM_NUMB AS designId
    INTO #received
    FROM inserted i
    JOIN deleted d
        ON d.PO_NUMB = i.PO_NUMB
        AND d.PO_LINE_NUMB = i.PO_LINE_NUMB
    WHERE NULLIF(LTRIM(RTRIM(i.DATE_RCVD)), '') IS NOT NULL
      AND NULLIF(LTRIM(RTRIM(d.DATE_RCVD)), '') IS NULL;

    IF NOT EXISTS (SELECT 1 FROM #received) RETURN;

    -- Status rows written below, so their timeline messages match exactly
    CREATE TABLE #statusInserted (po VARCHAR(50) NULL, designId VARCHAR(50) NULL);

    -- 1. Design RECEIVED: every line for this design on this PO has a date,
    --    and the design's latest status isn't already CANCELLED/RECEIVED
    INSERT INTO StyleMaster.dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
        po,
        designId,
        quoteRequest,
        [status]
    )
    OUTPUT inserted.po, inserted.designId INTO #statusInserted (po, designId)
    SELECT
        r.po,
        r.designId,
        NULL,
        'RECEIVED'
    FROM #received r
    CROSS APPLY (
        SELECT TOP (1) tl.[status]
        FROM StyleMaster.dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
        WHERE tl.po = r.po
            AND tl.designId = r.designId
            AND tl.quoteRequest IS NULL
        ORDER BY tl.id DESC
    ) latest    -- CROSS APPLY: no timeline = not offshore = skip
    WHERE latest.[status] NOT IN ('CANCELLED', 'RECEIVED')
      AND NOT EXISTS (
          SELECT 1 FROM dbo.PO11 p11
          WHERE p11.PO_NUMB = r.po
            AND p11.ITEM_NUMB = r.designId
            AND NULLIF(LTRIM(RTRIM(p11.DATE_RCVD)), '') IS NULL
      );

    -- 2. PO RECEIVED: no non-cancelled line on the PO is still missing a date
    INSERT INTO StyleMaster.dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
        po,
        designId,
        quoteRequest,
        [status]
    )
    OUTPUT inserted.po, inserted.designId INTO #statusInserted (po, designId)
    SELECT DISTINCT
        r.po,
        NULL,
        NULL,
        'RECEIVED'
    FROM #received r
    WHERE EXISTS (
            SELECT 1
            FROM StyleMaster.dbo.OFFSHORE_DESIGN_ORDER_HDR hdr
            WHERE hdr.po = r.po
        ) -- Checks if PO is an offshore order
        AND NOT EXISTS (
            SELECT 1 FROM StyleMaster.dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
            WHERE tl.po = r.po
                AND tl.designId IS NULL
                AND tl.quoteRequest IS NULL
                AND tl.[status] = 'RECEIVED'
        )  -- Checks if PO is not already closed / received
        AND NOT EXISTS (
            SELECT 1
            FROM dbo.PO11 p11
            OUTER APPLY (
                SELECT TOP (1) tl.[status]
                FROM StyleMaster.dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
                WHERE tl.po = p11.PO_NUMB AND tl.designId = p11.ITEM_NUMB AND tl.quoteRequest IS NULL
                ORDER BY tl.id DESC
            ) latest
            WHERE p11.PO_NUMB = r.po
                AND NULLIF(LTRIM(RTRIM(p11.DATE_RCVD)), '') IS NULL
                AND ISNULL(latest.[status], '') <> 'CANCELLED'   -- cancelled lines don't block closing
        );

    -- 2b. Close the demand behind each design received above (status 2 Ordered -> 3 Received), matching
    --     ApproveOffshoreDesignOrderPO. A design can have ORDER, IN_HOUSE and BONUS rows, so every row for it
    --     on this PO moves. Reorder POs claim no demand, so zero rows is normal. Idempotent via status = 2.
    UPDATE demand
    SET demand.[status] = 3
    FROM StyleMaster.dbo.DESIGN_ORDERS demand
    JOIN #statusInserted s
        ON s.po = demand.po
        AND s.designId = demand.design
    WHERE s.designId IS NOT NULL
        AND demand.[status] = 2;

    -- 3. Timeline message for each status row written above
    INSERT INTO StyleMaster.dbo.OFFSHORE_DESIGN_TIMELINE (
        po,
        designId,
        quoteRequest,
        createdBy,
        messageType,
        [message]
    )
    SELECT
        s.po,
        s.designId,
        NULL,
        @actor,
        'LW_USER',
        CASE
            WHEN s.designId IS NOT NULL THEN CONCAT(
                'Received - Design | ', @actor, CHAR(13), CHAR(10),
                'Design ', s.designId, ' has been received'
            )
            ELSE CONCAT(
                'Received - PO | ', @actor, CHAR(13), CHAR(10),
                'All designs on PO ', s.po, ' have been received'
            )
        END
    FROM #statusInserted s
    ORDER BY CASE WHEN s.designId IS NULL THEN 1 ELSE 0 END, s.designId;
END;
GO
