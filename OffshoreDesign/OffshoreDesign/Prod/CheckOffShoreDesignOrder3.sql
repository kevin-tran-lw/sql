CREATE OR ALTER PROCEDURE dbo.CheckOffShoreDesignOrder3
    @id NVARCHAR(40),
    @allocated dbo.design READONLY,
    @physicalSamples dbo.design READONLY,
    @orderIncludesOFT BIT = 0 OUTPUT,
    -- Order Bonus quantities from Manager's Approval. Applied only when @applyBonus = 1; other
    -- callers leave the order's existing bonus as it is.
    @bonus dbo.OffshoreBonusDesign READONLY,
    @applyBonus BIT = 0,
    -- New designs selected during Manager Approval to skip the vendor Sample Request for rush work.
    @bypassSample dbo.design READONLY,
    -- CSR who approved the order. Non-approval callers may omit this and are recorded as System.
    @approvedBy NVARCHAR(200) = NULL,
    -- Kevin-only application option for exercising the Offshore workflow without merging the
    -- generated demand into production ORDER, IN_HOUSE, or ORDER_BONUS demand. 
    -- THIS IS A TEST ONLY BIT FOR CREATING TEST DATA, DEFAULT 0 WILL RUN THE SP AS NORMAL
    @testData BIT = 0,
    -- Optional JSON object mapping design IDs to {type, quantity}. Legacy format strings default to one.
    @sampleRequests NVARCHAR(MAX) = NULL,
    -- Newly depleted waiting designs as JSON. Read only after committing the outer transaction.
    @lostGroupedDemand NVARCHAR(MAX) = NULL OUTPUT,
    -- Optional Manager Approval pairs: [{ "design": "...", "partner": "...", "groupedBy": "..." }].
    @moqGroups NVARCHAR(MAX) = NULL
AS
BEGIN
    /*
    	Author: Kevin Tran
        Created: 9/17/2026
        Purpose:
            Recalculates and synchronizes Offshore Design demand for a submitted customer order.

        Process:
            - Builds #offShoreSKUs through dbo.BuildOffShoreSKUs from explicit, catalog, and
            in-stock decoration sources, normalized to parent design IDs, excluding allocated
            drop-ship designs, with the appropriate active Offshore vendor for each design.
            - Updates existing active DESIGN_ORDERS quantities using only the difference
            between the newly calculated order quantity and the quantity previously recorded
            for this customer order.
            - Updates existing DESIGN_ORDER_DTL rows so each order continues to reflect
            its current contribution to the active Design Order.
            - Removes demand and detail rows for designs that were previously on the order but
            have since been removed.
            - Deletes active Design Order records whose total remaining demand reaches zero.
            - Creates new active Design Order and detail records for newly added designs.
            - Keeps this order's ORDER_BONUS (orderType 3) demand in line with the Order Bonus
            quantities when @applyBonus = 1, and always removes bonus for designs no longer on
            the order.
            - Creates required Sample Requests and Quote Requests when eligible, along with
            their associated timeline and status records.
            - Runs all persistent changes in a transaction so rerunning the procedure for the
            same customer order updates existing demand instead of double-counting it.
    */

    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @orderIncludesOFT = 0;

    DECLARE @approvalActor NVARCHAR(200) = COALESCE(NULLIF(LTRIM(RTRIM(@approvedBy)), ''), 'System');
    DECLARE @demandOrderType INT = CASE WHEN @testData = 1 THEN 4 ELSE 1 END;

    BEGIN TRY

        DECLARE @orderNumb NVARCHAR(80) = (
            SELECT numb
            FROM ORDER_HDR
            WHERE id = @id
        );

        -- Drops table if it exists and creates it
        IF OBJECT_ID(N'tempdb..#offShoreSKUs') IS NOT NULL
            DROP TABLE #offShoreSKUs;
    
        CREATE TABLE #offShoreSKUs (
            id          VARCHAR(12)     NOT NULL,
            method      VARCHAR(4)      NOT NULL,
            vendor      VARCHAR(5),
            quantity    INT             NOT NULL
        );

        -- Builds the order's Offshore designs and suggested vendors (shared with the Order Bonus dialog).
        EXEC dbo.BuildOffShoreSKUs @id = @id, @allocated = @allocated;

        IF @testData = 1
            UPDATE #offShoreSKUs SET vendor = '00000';
        
        -- Removes designs that have a PO cut already for that design.
        DELETE a
        FROM #offShoreSKUs a
        WHERE EXISTS (
            SELECT 1
            FROM dbo.DESIGN_ORDER_DTL dtl
            JOIN dbo.DESIGN_ORDERS do ON do.id = dtl.id
            WHERE dtl.orderId = @id
            AND do.design = a.id
            AND do.orderType = @demandOrderType
            AND do.po IS NOT NULL
            AND do.[status] <> 99
        );


        BEGIN TRANSACTION;
        /*
            The following actions are taken in order:

            1. Update quantities of existing active DESIGN_ORDERS records using the difference
               between the newly calculated quantity and this order's previously recorded quantity.
            2. Update existing DESIGN_ORDER_DTL rows to reflect this order's current quantity.
            3. Subtract demand for designs that have since been removed from this order.
            4. Delete DESIGN_ORDER_DTL rows for designs removed from this order.
            5. Delete ungrouped active DESIGN_ORDERS records with no remaining demand.
            6. Insert missing active DESIGN_ORDERS records for newly added designs.
            7. Insert missing DESIGN_ORDER_DTL rows linking this order to its Design Orders.
            7a. Sync this order's ORDER_BONUS (orderType 3) demand and detail rows.
            7b. Reconcile zero demand for MOQ groups after both demand types are synced.
            7c. Re-link orphaned live requests to this order's re-created Design Order.
            8. Insert required Sample Requests and capture inserted rows.
            9. Insert Sample Request timeline/status records.
            10. Insert Art Production Requests for designs missing production files.
            11. Insert missing Quote Requests and capture inserted rows.
            12. Insert Quote Request timeline/status records.
        */

        DECLARE @adjusted Table (
            designId VARCHAR(12),
            quantityDifference INT,
            previousQuantity INT,
            newQuantity INT,
            depletedDemandId INT
        )

        UPDATE do
        SET do.quantity =
            do.quantity + (a.quantity - ISNULL(dod.quantity, 0))
        OUTPUT
            INSERTED.design,
            a.quantity - ISNULL(dod.quantity, 0),
            ISNULL(dod.quantity, 0),
            a.quantity,
            CASE WHEN DELETED.quantity > 0 AND INSERTED.quantity <= 0 THEN INSERTED.id END
        INTO @adjusted (
            designId,
            quantityDifference,
            previousQuantity,
            newQuantity,
            depletedDemandId
        )
        FROM #offShoreSKUs a
        JOIN DESIGN_ORDERS do
            ON a.id = do.design
        LEFT JOIN DESIGN_ORDER_DTL dod
            ON dod.id = do.id
            AND dod.orderId = @id
        WHERE do.orderType = @demandOrderType
            AND do.[status] < 2 -- Important, this is the condition that allows more quantity to be added to an 'ACTIVE' Offshore Design Order before a PO is cut  

        -- Updates the Order Detail record with the new quantity for design *if changed
        UPDATE dod
        SET dod.quantity = dod.quantity + a.quantityDifference
        FROM DESIGN_ORDER_DTL dod
        JOIN DESIGN_ORDERS do
            ON do.id = dod.id
        JOIN @adjusted a
            ON a.designId = do.design
        WHERE dod.orderId = @id
            AND do.[status] < 2
            AND do.orderType = @demandOrderType;

        INSERT INTO dbo.ORDER_TIMELINE (
            id, 
            orderId,
            [date],
            [type],
            comment,
            [user]
        ) 
        SELECT 
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CONCAT('Order #', @orderNumb, ' adjusted Offshore demand quantity for design ', a.designId, ' from ', a.previousQuantity, ' to ', a.newQuantity, '.'),
            'no-reply@levelwear.com'
        FROM @adjusted a
        WHERE a.previousQuantity <> a.newQuantity;

        DECLARE @removedOrderDemand TABLE (depletedDemandId INT);

        -- Updates the Design Order quantity to remove any Designs that have since been removed entirely from an order.
        UPDATE do
        SET do.quantity = do.quantity - dod.quantity
        OUTPUT CASE WHEN DELETED.quantity > 0 AND INSERTED.quantity <= 0 THEN INSERTED.id END
        INTO @removedOrderDemand (depletedDemandId)
        FROM DESIGN_ORDERS do
        JOIN DESIGN_ORDER_DTL dod
            ON dod.id = do.id
        WHERE dod.orderId = @id
            AND do.[status] < 2
            AND do.orderType = @demandOrderType
            AND NOT EXISTS (
                SELECT 1
                FROM #offShoreSKUs sku
                WHERE sku.id = do.design
            )

        -- Removes Design Order Detail records if that design in its entirety has been removed from the order
        DELETE dod
        FROM DESIGN_ORDER_DTL dod
        JOIN DESIGN_ORDERS do
            ON do.id = dod.id
        WHERE dod.orderId = @id
            AND do.[status] < 2
            AND do.orderType = @demandOrderType
            AND NOT EXISTS (
                SELECT 1
                FROM #offShoreSKUs sku
                WHERE sku.id = do.design
            );
        
        -- Grouped rows remain until the ORDER_BONUS sync can account for any new demand.
        DELETE FROM DESIGN_ORDERS
        WHERE [status] < 2
            AND orderType = @demandOrderType
            AND quantity <= 0
            AND groupedDesign IS NULL
            AND groupedPo IS NULL;

        -- Adds a Design Order record if an 'active' record doesn't exist for that design.
        DECLARE @demandInserted TABLE (
            designId VARCHAR(12) NOT NULL,
            quantity INT NOT NULL
        );

        INSERT INTO DESIGN_ORDERS (
            design,
            vendor,
            createdOn,
            [status],
            quantity,
            createBy,
            orderType,
            groupedDesign,
            groupedPo
        )
        OUTPUT
            INSERTED.design,
            INSERTED.quantity
        INTO @demandInserted (
            designId,
            quantity
        )
        SELECT 
            a.id,
            a.vendor,
            GETDATE(),
            1,
            a.quantity,
            'no-reply@levelwear.com',
            @demandOrderType,
            demandLink.groupedDesign,
            demandLink.groupedPo
        FROM #offShoreSKUs a
        OUTER APPLY (
            SELECT TOP (1) linked.groupedDesign, linked.groupedPo
            FROM dbo.DESIGN_ORDERS linked WITH (UPDLOCK, HOLDLOCK)
            WHERE linked.design = a.id
                AND linked.vendor = a.vendor
                AND linked.po IS NULL
                AND linked.[status] < 2
                AND ((@demandOrderType = 1 AND linked.orderType IN (1, 2, 3))
                    OR (@demandOrderType = 4 AND linked.orderType = 4))
                AND (linked.groupedDesign IS NOT NULL OR linked.groupedPo IS NOT NULL)
            ORDER BY CASE WHEN linked.groupedPo IS NOT NULL THEN 0 ELSE 1 END, linked.id
        ) demandLink
        WHERE NOT EXISTS (
            SELECT 1
            FROM DESIGN_ORDERS do WITH (UPDLOCK, SERIALIZABLE)
            WHERE do.design = a.id
                AND do.[status] < 2
                AND do.orderType = @demandOrderType
        )

        -- Adds new Order Detail records for a design tied to an order if it does not exist.
        INSERT INTO dbo.DESIGN_ORDER_DTL (
            id,
            orderId,
            quantity
        )
        SELECT
            do.id,
            @id,
            sku.quantity
        FROM #offShoreSKUs sku
        JOIN dbo.DESIGN_ORDERS do
            ON do.design = sku.id
            AND do.[status] < 2
            AND do.orderType = @demandOrderType
        WHERE NOT EXISTS (
            SELECT 1
            FROM DESIGN_ORDER_DTL dod
            WHERE dod.id = do.id
                AND dod.orderId = @id
        );

        INSERT INTO dbo.ORDER_TIMELINE (
            id, 
            orderId,
            [date],
            [type],
            comment,
            [user]
        ) 
        SELECT 
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CONCAT('Order #', @orderNumb, ' created Offshore demand of quantity ', a.quantity, ' for design ', a.designId, '.'),
            'no-reply@levelwear.com'
        FROM @demandInserted a;

        -- ===================================== Order Bonus ========================================
        -- ORDER_BONUS (orderType 3) is extra stock a manager adds on top of this order's demand at
        -- Manager's Approval. Like ORDER demand, there is one active record per design, with one
        -- detail row per customer order holding that order's bonus share.

        DECLARE @bonusAdjusted TABLE (
            designId VARCHAR(12) NOT NULL,
            previousQuantity INT NOT NULL,
            newQuantity INT NOT NULL,
            depletedDemandId INT
        );

        -- Removes bonus for designs that are no longer on this order, whether or not a bonus was submitted.
        UPDATE do
        SET do.quantity = do.quantity - dod.quantity
        OUTPUT
            INSERTED.design,
            dod.quantity,
            0,
            CASE WHEN DELETED.quantity > 0 AND INSERTED.quantity <= 0 THEN INSERTED.id END
        INTO @bonusAdjusted (
            designId,
            previousQuantity,
            newQuantity,
            depletedDemandId
        )
        FROM DESIGN_ORDERS do
        JOIN DESIGN_ORDER_DTL dod
            ON dod.id = do.id
        WHERE dod.orderId = @id
            AND do.[status] < 2
            AND do.orderType = 3
            AND @testData = 0
            AND NOT EXISTS (
                SELECT 1
                FROM #offShoreSKUs sku
                WHERE sku.id = do.design
            );

        DELETE dod
        FROM DESIGN_ORDER_DTL dod
        JOIN DESIGN_ORDERS do
            ON do.id = dod.id
        WHERE dod.orderId = @id
            AND do.[status] < 2
            AND do.orderType = 3
            AND @testData = 0
            AND NOT EXISTS (
                SELECT 1
                FROM #offShoreSKUs sku
                WHERE sku.id = do.design
            );

        IF @applyBonus = 1 AND @testData = 0
        BEGIN
            -- Every Offshore design on the order gets a target; designs left out of @bonus target 0.
            DECLARE @targetBonus TABLE (
                designId VARCHAR(12) NOT NULL PRIMARY KEY,
                vendor VARCHAR(5) NULL,
                quantity INT NOT NULL
            );

            INSERT INTO @targetBonus (
                designId,
                vendor,
                quantity
            )
            SELECT
                sku.id,
                sku.vendor,
                ISNULL(bonus.quantity, 0)
            FROM #offShoreSKUs sku
            LEFT JOIN @bonus bonus
                ON bonus.id = sku.id;

            -- Moves existing active bonus records by the change in this order's share.
            UPDATE do
            SET do.quantity = do.quantity + (target.quantity - ISNULL(dod.quantity, 0))
            OUTPUT
                INSERTED.design,
                ISNULL(dod.quantity, 0),
                target.quantity,
                CASE WHEN DELETED.quantity > 0 AND INSERTED.quantity <= 0 THEN INSERTED.id END
            INTO @bonusAdjusted (
                designId,
                previousQuantity,
                newQuantity,
                depletedDemandId
            )
            FROM @targetBonus target
            JOIN DESIGN_ORDERS do
                ON do.design = target.designId
                AND do.[status] < 2
                AND do.orderType = 3
            LEFT JOIN DESIGN_ORDER_DTL dod
                ON dod.id = do.id
                AND dod.orderId = @id
            WHERE target.quantity <> ISNULL(dod.quantity, 0);

            UPDATE dod
            SET dod.quantity = target.quantity
            FROM DESIGN_ORDER_DTL dod
            JOIN DESIGN_ORDERS do
                ON do.id = dod.id
            JOIN @targetBonus target
                ON target.designId = do.design
            WHERE dod.orderId = @id
                AND do.[status] < 2
                AND do.orderType = 3
                AND target.quantity > 0;

            DELETE dod
            FROM DESIGN_ORDER_DTL dod
            JOIN DESIGN_ORDERS do
                ON do.id = dod.id
            JOIN @targetBonus target
                ON target.designId = do.design
            WHERE dod.orderId = @id
                AND do.[status] < 2
                AND do.orderType = 3
                AND target.quantity = 0;

            -- Adds an active bonus record for designs that have none yet.
            INSERT INTO DESIGN_ORDERS (
                design,
                vendor,
                createdOn,
                [status],
                quantity,
                createBy,
                orderType,
                groupedDesign,
                groupedPo
            )
            OUTPUT
                INSERTED.design,
                0,
                INSERTED.quantity
            INTO @bonusAdjusted (
                designId,
                previousQuantity,
                newQuantity
            )
            SELECT
                target.designId,
                target.vendor,
                GETDATE(),
                1,
                target.quantity,
                'no-reply@levelwear.com',
                3,
                demandLink.groupedDesign,
                demandLink.groupedPo
            FROM @targetBonus target
            OUTER APPLY (
                SELECT TOP (1) linked.groupedDesign, linked.groupedPo
                FROM dbo.DESIGN_ORDERS linked WITH (UPDLOCK, HOLDLOCK)
                WHERE linked.design = target.designId
                    AND linked.vendor = target.vendor
                    AND linked.po IS NULL
                    AND linked.[status] < 2
                    AND linked.orderType IN (1, 2, 3)
                    AND (linked.groupedDesign IS NOT NULL OR linked.groupedPo IS NOT NULL)
                ORDER BY CASE WHEN linked.groupedPo IS NOT NULL THEN 0 ELSE 1 END, linked.id
            ) demandLink
            WHERE target.quantity > 0
                AND NOT EXISTS (
                    SELECT 1
                    FROM DESIGN_ORDERS do WITH (UPDLOCK, SERIALIZABLE)
                    WHERE do.design = target.designId
                        AND do.[status] < 2
                        AND do.orderType = 3
                );

            INSERT INTO dbo.DESIGN_ORDER_DTL (
                id,
                orderId,
                quantity
            )
            SELECT
                do.id,
                @id,
                target.quantity
            FROM @targetBonus target
            JOIN dbo.DESIGN_ORDERS do
                ON do.design = target.designId
                AND do.[status] < 2
                AND do.orderType = 3
            WHERE target.quantity > 0
                AND NOT EXISTS (
                    SELECT 1
                    FROM DESIGN_ORDER_DTL dod
                    WHERE dod.id = do.id
                        AND dod.orderId = @id
                );
        END;

        -- Removes active bonus records with no remaining bonus, along with any zero detail rows left on them.
        DELETE dod
        FROM DESIGN_ORDER_DTL dod
        JOIN DESIGN_ORDERS do
            ON do.id = dod.id
        WHERE do.[status] < 2
            AND do.orderType = 3
            AND do.quantity <= 0
            AND @testData = 0;

        DELETE FROM DESIGN_ORDERS
        WHERE [status] < 2
            AND orderType = 3
            AND quantity <= 0
            AND @testData = 0
            AND groupedDesign IS NULL
            AND groupedPo IS NULL;

        -- Reconcile grouped rows after both demand types have had a chance to replace lost demand.
        -- Only designs whose grouped row this call depleted are examined, found by row id, so a call that
        -- depletes no grouped demand (every call until grouping is in use) reads and locks nothing else.
        DECLARE @zeroGroupedRows TABLE (
            id INT NOT NULL PRIMARY KEY,
            designId CHAR(12) NOT NULL,
            vendor VARCHAR(5) NULL,
            groupedDesign CHAR(12) NULL,
            groupedPo CHAR(6) NULL,
            keepRow BIT NOT NULL,
            justDepleted BIT NOT NULL
        );

        DECLARE @depletedDesigns TABLE (
            designId CHAR(12) NOT NULL,
            vendor VARCHAR(5) NULL
        );

        ;WITH depleted AS (
            SELECT depletedDemandId FROM @adjusted WHERE depletedDemandId IS NOT NULL
            UNION
            SELECT depletedDemandId FROM @removedOrderDemand WHERE depletedDemandId IS NOT NULL
            UNION
            SELECT depletedDemandId FROM @bonusAdjusted WHERE depletedDemandId IS NOT NULL
        )
        INSERT INTO @depletedDesigns (designId, vendor)
        SELECT DISTINCT demand.design, demand.vendor
        FROM depleted
        JOIN dbo.DESIGN_ORDERS demand ON demand.id = depleted.depletedDemandId
        WHERE demand.groupedDesign IS NOT NULL OR demand.groupedPo IS NOT NULL;

        ;WITH depleted AS (
            SELECT depletedDemandId FROM @adjusted WHERE depletedDemandId IS NOT NULL
            UNION
            SELECT depletedDemandId FROM @removedOrderDemand WHERE depletedDemandId IS NOT NULL
            UNION
            SELECT depletedDemandId FROM @bonusAdjusted WHERE depletedDemandId IS NOT NULL
        ), zeroGroupedRows AS (
            SELECT
                demand.id, demand.design, demand.vendor,
                demand.groupedDesign, demand.groupedPo,
                ROW_NUMBER() OVER (
                    PARTITION BY demand.design, demand.vendor
                    ORDER BY CASE WHEN demand.groupedPo IS NOT NULL THEN 0 ELSE 1 END, demand.id
                ) AS rowRank,
                MAX(CASE WHEN depleted.depletedDemandId IS NOT NULL THEN 1 ELSE 0 END) OVER (
                    PARTITION BY demand.design, demand.vendor
                ) AS justDepleted
            FROM @depletedDesigns scope
            JOIN dbo.DESIGN_ORDERS demand WITH (UPDLOCK, HOLDLOCK)
                ON demand.design = scope.designId
                AND demand.vendor = scope.vendor
            LEFT JOIN depleted ON depleted.depletedDemandId = demand.id
            WHERE demand.po IS NULL
                AND demand.[status] < 2
                AND demand.quantity <= 0
                AND ((@demandOrderType IN (1, 4) AND demand.orderType = @demandOrderType)
                    OR (@testData = 0 AND demand.orderType = 3))
                AND (demand.groupedDesign IS NOT NULL OR demand.groupedPo IS NOT NULL)
        )
        INSERT INTO @zeroGroupedRows (
            id, designId, vendor, groupedDesign, groupedPo, keepRow, justDepleted
        )
        SELECT
            candidate.id, candidate.design, candidate.vendor,
            candidate.groupedDesign, candidate.groupedPo,
            CASE WHEN candidate.groupedPo IS NOT NULL AND candidate.rowRank = 1
                AND NOT EXISTS (
                    SELECT 1
                    FROM dbo.DESIGN_ORDERS remaining WITH (UPDLOCK, HOLDLOCK)
                    WHERE remaining.design = candidate.design
                        AND remaining.vendor = candidate.vendor
                        AND remaining.po IS NULL
                        AND remaining.[status] < 2
                        AND ((@testData = 0 AND remaining.orderType IN (1, 2, 3))
                            OR (@testData = 1 AND remaining.orderType = 4))
                        AND NOT EXISTS (SELECT 1 FROM zeroGroupedRows other WHERE other.id = remaining.id)
                )
            THEN 1 ELSE 0 END,
            candidate.justDepleted
        FROM zeroGroupedRows candidate;

        UPDATE demand
        SET quantity = 0
        FROM dbo.DESIGN_ORDERS demand
        JOIN @zeroGroupedRows candidate ON candidate.id = demand.id
        WHERE candidate.keepRow = 1 AND demand.quantity <> 0;

        DELETE demand
        FROM dbo.DESIGN_ORDERS demand
        JOIN @zeroGroupedRows candidate ON candidate.id = demand.id
        WHERE candidate.keepRow = 0;

        -- Clear a reciprocal link only when the other design lost its last active row.
        UPDATE partner
        SET groupedDesign = NULL
        FROM dbo.DESIGN_ORDERS partner
        JOIN @zeroGroupedRows removed
            ON removed.groupedDesign = partner.design
            AND removed.vendor = partner.vendor
            AND removed.designId = partner.groupedDesign
        WHERE removed.keepRow = 0
            AND removed.groupedPo IS NULL
            AND partner.groupedPo IS NULL
            AND partner.po IS NULL
            AND partner.[status] < 2
            AND ((@testData = 0 AND partner.orderType IN (1, 2, 3))
                OR (@testData = 1 AND partner.orderType = 4))
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.DESIGN_ORDERS remaining WITH (UPDLOCK, HOLDLOCK)
                WHERE remaining.design = removed.designId
                    AND remaining.vendor = removed.vendor
                    AND remaining.po IS NULL
                    AND remaining.[status] < 2
                    AND ((@testData = 0 AND remaining.orderType IN (1, 2, 3))
                        OR (@testData = 1 AND remaining.orderType = 4))
            );

        DECLARE @lostCommitments TABLE (
            designId CHAR(12) NOT NULL,
            groupedPo CHAR(6) NOT NULL,
            commitment INT NOT NULL
        );

        INSERT INTO @lostCommitments (designId, groupedPo, commitment)
        SELECT
            waiting.designId, waiting.groupedPo,
            CASE WHEN firstLine.unitCount < 80 THEN 80 - firstLine.unitCount ELSE 0 END
        FROM @zeroGroupedRows waiting
        JOIN dbo.OFFSHORE_DESIGN_ORDER_DTL firstLine
            ON firstLine.po = waiting.groupedPo
            AND firstLine.designId = waiting.groupedDesign
            AND firstLine.cancelledAt IS NULL
        JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR firstPo
            ON firstPo.po = firstLine.po
            AND firstPo.vendor = waiting.vendor
            AND firstPo.cancelledAt IS NULL
        WHERE waiting.keepRow = 1 AND waiting.justDepleted = 1;

        INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
            po, designId, quoteRequest, createdBy, messageType, [message]
        )
        SELECT
            lost.groupedPo, lost.designId, 0, 'no-reply@levelwear.com', 'SYSTEM',
            CONCAT('Grouped design ', RTRIM(lost.designId), ' no longer has demand. Its MOQ commitment of ',
                lost.commitment, ' needs a decision.')
        FROM @lostCommitments lost;

        SET @lostGroupedDemand = (
            SELECT RTRIM(designId) AS designId, RTRIM(groupedPo) AS groupedPo, commitment
            FROM @lostCommitments
            ORDER BY designId, groupedPo
            FOR JSON PATH
        );

        INSERT INTO dbo.ORDER_TIMELINE (
            id,
            orderId,
            [date],
            [type],
            comment,
            [user]
        )
        SELECT
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CASE
                WHEN a.previousQuantity = 0
                    THEN CONCAT('Order #', @orderNumb, ' added Offshore Order Bonus of quantity ', a.newQuantity, ' for design ', a.designId, '.')
                WHEN a.newQuantity = 0
                    THEN CONCAT('Order #', @orderNumb, ' removed Offshore Order Bonus of quantity ', a.previousQuantity, ' for design ', a.designId, '.')
                ELSE CONCAT('Order #', @orderNumb, ' adjusted Offshore Order Bonus for design ', a.designId, ' from ', a.previousQuantity, ' to ', a.newQuantity, '.')
            END,
            'no-reply@levelwear.com'
        FROM @bonusAdjusted a
        WHERE a.previousQuantity <> a.newQuantity;

        UPDATE sr
        SET sr.designOrdersId = replacement.id
        FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sr
        CROSS APPLY (
            SELECT TOP (1) demand.id
            FROM dbo.DESIGN_ORDERS demand
            WHERE demand.design = sr.designId
                AND demand.vendor = sr.vendor
                AND demand.[status] < 2
                AND demand.po IS NULL
                AND demand.orderType = @demandOrderType
                AND EXISTS (
                    SELECT 1
                    FROM dbo.DESIGN_ORDER_DTL detail
                    WHERE detail.id = demand.id
                        AND detail.orderId = @id
                        AND detail.quantity > 0
                )
            ORDER BY demand.id DESC
        ) replacement
        WHERE sr.cancelledAt IS NULL
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.DESIGN_ORDERS original
                WHERE original.id = sr.designOrdersId
            )
            -- Approved requests are re-linked too: an approved request stays the design and vendor's only
            -- non-cancelled request, so it never comes back through the insert below. Skipped once a PO has been
            -- placed for the design and vendor since the request was created, so a completed earlier cycle's
            -- sample cannot attach to a repeat order and bring its history with it.
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.OFFSHORE_DESIGN_ORDER_HDR poHeader
                JOIN dbo.OFFSHORE_DESIGN_ORDER_DTL poLine ON poLine.po = poHeader.po
                WHERE poHeader.vendor = sr.vendor
                    AND poLine.designId = sr.designId
                    AND poHeader.cancelledAt IS NULL
                    AND poLine.cancelledAt IS NULL
                    AND poHeader.createdAt >= sr.createdAt
            );

        /*
            Re-link orphaned Quote Requests. Deleting a Design Order (for example when an order is returned to
            Manager's Approval) sets designOrdersId to NULL on its Quote Request. The Quote Requests step below
            will not create a new request while a live one exists, so without this the live quote stays detached
            from the Design Order this approval re-creates.
            - Only live requests (not closed 99 or retired 98) whose Design Order no longer exists.
            - Skipped once a PO has been placed for the design and vendor since the request was created, so an
              older completed quote cannot attach to a repeat order and bring its history with it.
        */
        UPDATE qr
        SET qr.designOrdersId = replacement.id
        FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST qr
        CROSS APPLY (
            SELECT TOP (1) demand.id
            FROM dbo.DESIGN_ORDERS demand
            WHERE demand.design = qr.designId
                AND demand.vendor = qr.vendor
                AND demand.[status] < 2
                AND demand.po IS NULL
                AND demand.orderType = @demandOrderType
                AND EXISTS (
                    SELECT 1
                    FROM dbo.DESIGN_ORDER_DTL detail
                    WHERE detail.id = demand.id
                        AND detail.orderId = @id
                        AND detail.quantity > 0
                )
            ORDER BY demand.id DESC
        ) replacement
        WHERE ISNULL(qr.[status], 0) NOT IN (98, 99)
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.DESIGN_ORDERS original
                WHERE original.id = qr.designOrdersId
            )
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.OFFSHORE_DESIGN_ORDER_HDR poHeader
                JOIN dbo.OFFSHORE_DESIGN_ORDER_DTL poLine ON poLine.po = poHeader.po
                WHERE poHeader.vendor = qr.vendor
                    AND poLine.designId = qr.designId
                    AND poHeader.cancelledAt IS NULL
                    AND poLine.cancelledAt IS NULL
                    AND poHeader.createdAt >= qr.createdAt
            );

        -- Apply Manager Approval groups before checking whether either design needs a sample.
        DECLARE @moqMembers TABLE (
            designId VARCHAR(12) NOT NULL PRIMARY KEY,
            partnerId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            groupedBy NVARCHAR(200) NOT NULL,
            groupQuantity INT NOT NULL,
            alreadyGrouped BIT NOT NULL DEFAULT 0
        );

        IF @moqGroups IS NOT NULL
        BEGIN
            IF @demandOrderType NOT IN (1, 4)
                THROW 50030, 'MOQ grouping is only available for regular Offshore demand.', 1;

            IF ISJSON(@moqGroups) <> 1
                THROW 50030, 'MOQ groups must be a JSON array of design pairs.', 1;

            -- Wrapping the payload exposes its JSON type without requiring SQL Server 2022.
            IF NOT EXISTS (SELECT 1 FROM OPENJSON(CONCAT(N'[', @moqGroups, N']')) WHERE [type] = 4)
                THROW 50030, 'MOQ groups must be a JSON array of design pairs.', 1;

            DECLARE @moqPairs TABLE (
                designId VARCHAR(12) NULL,
                partnerId VARCHAR(12) NULL,
                groupedBy NVARCHAR(200) NULL,
                vendor VARCHAR(5) NULL
            );

            INSERT INTO @moqPairs (designId, partnerId, groupedBy)
            SELECT
                CASE WHEN LEN(clean.designId) BETWEEN 1 AND 12 THEN clean.designId END,
                CASE WHEN LEN(clean.partnerId) BETWEEN 1 AND 12 THEN clean.partnerId END,
                CASE WHEN LEN(clean.groupedBy) BETWEEN 1 AND 200 THEN clean.groupedBy END
            FROM OPENJSON(@moqGroups) item
            OUTER APPLY OPENJSON(CASE WHEN item.[type] = 5 THEN item.[value] ELSE N'{}' END) WITH (
                designId NVARCHAR(MAX) '$.design',
                partnerId NVARCHAR(MAX) '$.partner',
                groupedBy NVARCHAR(MAX) '$.groupedBy'
            ) pair
            CROSS APPLY (
                SELECT LTRIM(RTRIM(pair.designId)) AS designId, LTRIM(RTRIM(pair.partnerId)) AS partnerId,
                    LTRIM(RTRIM(pair.groupedBy)) AS groupedBy
            ) clean;

            IF NOT EXISTS (SELECT 1 FROM @moqPairs)
                OR EXISTS (
                    SELECT 1 FROM @moqPairs
                    WHERE designId IS NULL OR partnerId IS NULL OR designId = partnerId OR groupedBy IS NULL
                )
                THROW 50031, 'Each MOQ group needs two different design IDs and the grouping manager''s email.', 1;

            IF EXISTS (
                SELECT designId
                FROM (SELECT designId FROM @moqPairs UNION ALL SELECT partnerId FROM @moqPairs) members
                GROUP BY designId
                HAVING COUNT(*) > 1
            )
                THROW 50032, 'A design can appear in only one MOQ group.', 1;

            -- Hold the active rows and key ranges for both designs through validation, linking and sample creation.
            DECLARE @moqDemand TABLE (
                id INT NOT NULL PRIMARY KEY,
                designId VARCHAR(12) NOT NULL,
                vendor VARCHAR(5) NOT NULL,
                orderType INT NOT NULL,
                quantity INT NULL,
                groupedDesign VARCHAR(12) NULL,
                groupedPo CHAR(6) NULL
            );

            INSERT INTO @moqDemand (id, designId, vendor, orderType, quantity, groupedDesign, groupedPo)
            SELECT demand.id, demand.design, demand.vendor, demand.orderType, demand.quantity,
                demand.groupedDesign, demand.groupedPo
            FROM (SELECT designId FROM @moqPairs UNION ALL SELECT partnerId FROM @moqPairs) member
            JOIN dbo.DESIGN_ORDERS demand WITH (UPDLOCK, HOLDLOCK)
                ON demand.design = member.designId
            WHERE demand.po IS NULL
                AND demand.[status] < 2
                AND NULLIF(LTRIM(RTRIM(demand.vendor)), '') IS NOT NULL
                AND ((@demandOrderType = 1 AND demand.orderType IN (1, 2, 3))
                    OR (@demandOrderType = 4 AND demand.orderType = 4));

            UPDATE pair
            SET vendor = orderVendor.vendor
            FROM @moqPairs pair
            CROSS APPLY (
                SELECT MIN(demand.vendor) AS vendor
                FROM @moqDemand demand
                JOIN dbo.DESIGN_ORDER_DTL detail ON detail.id = demand.id
                WHERE demand.designId = pair.designId
                    AND demand.orderType = @demandOrderType
                    AND demand.quantity > 0
                    AND detail.orderId = @id
                    AND detail.quantity > 0
                HAVING COUNT(DISTINCT demand.vendor) = 1
            ) orderVendor;

            IF EXISTS (SELECT 1 FROM @moqPairs WHERE vendor IS NULL)
                THROW 50033, 'The design being grouped must have active Offshore demand on this order with one vendor.', 1;

            -- A pair that is already linked to each other is accepted, so a retried approval does not fail on groups
            -- an earlier attempt committed. A link to a different design, or a groupedPo, is still refused.
            IF EXISTS (
                SELECT 1
                FROM @moqDemand demand
                JOIN (
                    SELECT designId, partnerId AS counterpart FROM @moqPairs
                    UNION ALL
                    SELECT partnerId, designId FROM @moqPairs
                ) requested ON requested.designId = demand.designId
                WHERE demand.groupedPo IS NOT NULL
                    OR (
                        demand.groupedDesign <> requested.counterpart
                        AND EXISTS (
                            SELECT 1
                            FROM dbo.DESIGN_ORDERS linked WITH (UPDLOCK, HOLDLOCK)
                            WHERE linked.design = demand.groupedDesign
                                AND linked.vendor = demand.vendor
                                AND linked.groupedDesign = demand.designId
                                AND linked.po IS NULL
                                AND linked.[status] < 2
                                AND ((@demandOrderType = 1 AND linked.orderType IN (1, 2, 3))
                                    OR (@demandOrderType = 4 AND linked.orderType = 4))
                        )
                    )
            )
                THROW 50034, 'A design already in an MOQ group or waiting on a grouped PO cannot be grouped again.', 1;

            IF EXISTS (
                SELECT 1
                FROM @moqPairs pair
                WHERE NOT EXISTS (
                    SELECT 1
                    FROM @moqDemand partner
                    WHERE partner.designId = pair.partnerId AND partner.vendor = pair.vendor AND partner.quantity > 0
                )
            )
                THROW 50035, 'The MOQ partner must have active demand with the same Offshore vendor.', 1;

            IF EXISTS (
                SELECT 1
                FROM @moqPairs pair
                OUTER APPLY (
                    SELECT TOP (1) design.method
                    FROM dbo.ORDER_DESIGNS design
                    WHERE design.id = pair.designId
                    ORDER BY design.variation
                ) designMethod
                OUTER APPLY (
                    SELECT TOP (1) design.method
                    FROM dbo.ORDER_DESIGNS design
                    WHERE design.id = pair.partnerId
                    ORDER BY design.variation
                ) partnerMethod
                WHERE NULLIF(LTRIM(RTRIM(designMethod.method)), '') IS NULL
                    OR NULLIF(LTRIM(RTRIM(partnerMethod.method)), '') IS NULL
                    OR designMethod.method <> partnerMethod.method
            )
                THROW 50036, 'Both designs in an MOQ group must have the same Offshore treatment.', 1;

            INSERT INTO @moqMembers (designId, partnerId, vendor, groupedBy, groupQuantity, alreadyGrouped)
            SELECT direction.designId, direction.partnerId, pair.vendor, pair.groupedBy, totals.groupQuantity,
                CASE WHEN NOT EXISTS (
                    SELECT 1
                    FROM @moqDemand linkedDemand
                    WHERE linkedDemand.vendor = pair.vendor
                        AND ((linkedDemand.designId = direction.designId
                                AND COALESCE(linkedDemand.groupedDesign, '') <> direction.partnerId)
                            OR (linkedDemand.designId = direction.partnerId
                                AND COALESCE(linkedDemand.groupedDesign, '') <> direction.designId))
                ) THEN 1 ELSE 0 END
            FROM @moqPairs pair
            CROSS APPLY (
                SELECT SUM(CASE WHEN demand.orderType IN (2, 4) THEN demand.quantity
                    ELSE CEILING(demand.quantity * 1.10) END) AS groupQuantity
                FROM @moqDemand demand
                WHERE demand.designId IN (pair.designId, pair.partnerId) AND demand.vendor = pair.vendor
            ) totals
            CROSS APPLY (VALUES (pair.designId, pair.partnerId), (pair.partnerId, pair.designId))
                direction(designId, partnerId);

            UPDATE demand
            SET groupedDesign = member.partnerId
            FROM dbo.DESIGN_ORDERS demand
            JOIN @moqDemand activeDemand ON activeDemand.id = demand.id
            JOIN @moqMembers member ON member.designId = activeDemand.designId AND member.vendor = activeDemand.vendor;

            -- Grouping is an audit message. The status timeline tracks PO, quote and sample state.
            INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
                po, designId, quoteRequest, createdBy, messageType, [message]
            )
            SELECT
                NULL, member.designId, 0, member.groupedBy, 'SYSTEM',
                CONCAT('Grouped with ', RTRIM(member.partnerId), ' for MOQ by ', @approvalActor)
            FROM @moqMembers member
            WHERE member.alreadyGrouped = 0;
        END;

        -- Pairs grouped by an earlier approval count as one for the Sample Request check too. A design on this
        -- order that is linked to a partner is added to @moqMembers with the pair's total: its own adjusted demand
        -- plus the partner's, or the partner's PO line quantity as is when the partner was ordered first.
        -- A pair is used only if the link is valid both ways, or the partner still has a non-cancelled PO line.
        DECLARE @moqLinked TABLE (
            designId VARCHAR(12) NOT NULL,
            partnerId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            groupedPo CHAR(6) NULL
        );

        INSERT INTO @moqLinked (designId, partnerId, vendor, groupedPo)
        SELECT DISTINCT link.designId, link.partnerId, link.vendor, link.groupedPo
        FROM (
            SELECT demand.design AS designId, demand.groupedDesign AS partnerId, demand.vendor, demand.groupedPo
            FROM #offShoreSKUs sku
            JOIN dbo.DESIGN_ORDERS demand ON demand.design = sku.id
            WHERE demand.po IS NULL
                AND demand.[status] < 2
                AND demand.groupedDesign IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(demand.vendor)), '') IS NOT NULL
                AND ((@demandOrderType = 1 AND demand.orderType IN (1, 2, 3))
                    OR (@demandOrderType = 4 AND demand.orderType = 4))
        ) link
        WHERE NOT EXISTS (SELECT 1 FROM @moqMembers member WHERE member.designId = link.designId)
            AND (
                EXISTS (
                    SELECT 1
                    FROM dbo.DESIGN_ORDERS partner
                    WHERE partner.design = link.partnerId
                        AND partner.vendor = link.vendor
                        AND partner.groupedDesign = link.designId
                        AND partner.po IS NULL
                        AND partner.[status] < 2
                        AND ((@demandOrderType = 1 AND partner.orderType IN (1, 2, 3))
                            OR (@demandOrderType = 4 AND partner.orderType = 4))
                )
                OR (
                    link.groupedPo IS NOT NULL
                    AND EXISTS (
                        SELECT 1
                        FROM dbo.OFFSHORE_DESIGN_ORDER_DTL firstLine
                        JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR firstPo ON firstPo.po = firstLine.po
                        WHERE firstLine.po = link.groupedPo
                            AND firstLine.designId = link.partnerId
                            AND firstLine.cancelledAt IS NULL
                            AND firstPo.vendor = link.vendor
                            AND firstPo.cancelledAt IS NULL
                    )
                )
            );

        -- The partner of an unordered pair is checked too, even when it is not on this order.
        INSERT INTO @moqLinked (designId, partnerId, vendor, groupedPo)
        SELECT linked.partnerId, linked.designId, linked.vendor, NULL
        FROM @moqLinked linked
        WHERE linked.groupedPo IS NULL
            AND NOT EXISTS (SELECT 1 FROM @moqLinked other WHERE other.designId = linked.partnerId)
            AND NOT EXISTS (SELECT 1 FROM @moqMembers member WHERE member.designId = linked.partnerId);

        INSERT INTO @moqMembers (designId, partnerId, vendor, groupedBy, groupQuantity)
        SELECT linked.designId, linked.partnerId, linked.vendor, @approvalActor,
            ownDemand.quantity
                + CASE WHEN linked.groupedPo IS NULL THEN partnerDemand.quantity ELSE COALESCE(firstLine.quantity, 0) END
        FROM (
            SELECT candidate.designId, candidate.partnerId, candidate.vendor, candidate.groupedPo,
                ROW_NUMBER() OVER (PARTITION BY candidate.designId ORDER BY candidate.partnerId) AS rn
            FROM @moqLinked candidate
        ) linked
        CROSS APPLY (
            SELECT COALESCE(SUM(CASE WHEN demand.orderType IN (2, 4) THEN demand.quantity
                ELSE CEILING(demand.quantity * 1.10) END), 0) AS quantity
            FROM dbo.DESIGN_ORDERS demand
            WHERE demand.design = linked.designId
                AND demand.vendor = linked.vendor
                AND demand.po IS NULL
                AND demand.[status] < 2
                AND ((@demandOrderType = 1 AND demand.orderType IN (1, 2, 3))
                    OR (@demandOrderType = 4 AND demand.orderType = 4))
        ) ownDemand
        CROSS APPLY (
            SELECT COALESCE(SUM(CASE WHEN demand.orderType IN (2, 4) THEN demand.quantity
                ELSE CEILING(demand.quantity * 1.10) END), 0) AS quantity
            FROM dbo.DESIGN_ORDERS demand
            WHERE demand.design = linked.partnerId
                AND demand.vendor = linked.vendor
                AND demand.po IS NULL
                AND demand.[status] < 2
                AND ((@demandOrderType = 1 AND demand.orderType IN (1, 2, 3))
                    OR (@demandOrderType = 4 AND demand.orderType = 4))
        ) partnerDemand
        OUTER APPLY (
            SELECT MAX(line.unitCount) AS quantity
            FROM dbo.OFFSHORE_DESIGN_ORDER_DTL line
            WHERE line.po = linked.groupedPo
                AND line.designId = linked.partnerId
                AND line.cancelledAt IS NULL
        ) firstLine
        WHERE linked.rn = 1;

        -- ===================================== Sample Requests ========================================

        DECLARE @sampleSelection TABLE (
            -- quantity is the physical sample count the manager entered. NULL for digital-only
            -- selections and for physical selections without one (the legacy list), which create
            -- one sample and leave an existing request's quantity unchanged.
            designId VARCHAR(12) PRIMARY KEY, photo BIT, physical BIT, quantity INT NULL
        );

        INSERT INTO @sampleSelection (designId, photo, physical, quantity)
        SELECT sku.id,
            CASE WHEN selection.mode = 'physical' THEN 0 ELSE 1 END,
            CASE WHEN selection.mode = 'digital' THEN 0 ELSE 1 END,
            CASE WHEN selection.mode <> 'digital'
                THEN TRY_CAST(JSON_VALUE(payload.selection, '$.quantity') AS INT) END
        FROM (SELECT DISTINCT id FROM #offShoreSKUs) sku
        LEFT JOIN OPENJSON(@sampleRequests) requested
            ON requested.[key] COLLATE DATABASE_DEFAULT = UPPER(RTRIM(sku.id))
        CROSS APPLY (
            SELECT CASE WHEN requested.[type] = 5 THEN requested.[value] END AS selection
        ) payload
        CROSS APPLY (
            SELECT COALESCE(
                JSON_VALUE(payload.selection, '$.type'),
                CASE WHEN requested.[type] = 1 THEN requested.[value] END,
                CASE WHEN EXISTS (SELECT 1 FROM @physicalSamples old WHERE old.id = sku.id) THEN 'both' END
            ) AS mode
        ) selection
        WHERE selection.mode IN ('digital', 'physical', 'both')
            AND NOT EXISTS (SELECT 1 FROM @bypassSample bypass WHERE bypass.id = sku.id);

        -- Merge the selected formats into the shared pending request for this design/vendor.
        -- Approved requests remain historical. As with the
        -- Sample Request page's Request Physical Sample action, a request already ACCEPTED, SENT or
        -- RECEIVED returns to ACCEPTED so the vendor ships the physical sample (also when the physical
        -- quantity goes up); REQUESTED and REJECTED keep their status.
        -- Manager Approval shows the pending request's current quantity, so an entered quantity
        -- replaces it, higher or lower. Requests saved before quantity existed count as one.
        DECLARE @samplePhysicalUpgraded TABLE (
            designId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            previousStatus VARCHAR(20) NULL,
            nextStatus VARCHAR(20) NULL,
            sampleRequestId INT NOT NULL,
            addedPhoto BIT NOT NULL,
            addedPhysical BIT NOT NULL,
            quantityChanged BIT NOT NULL,
            previousQuantity INT NULL,
            quantity INT NULL
        );

        -- (Previously compared the selected design ID with the INT request ID, which failed to convert.)
        UPDATE sampleRequest
        SET photo = CASE WHEN selected.photo = 1 THEN 1 ELSE sampleRequest.photo END,
            physical = CASE WHEN selected.physical = 1 THEN 1 ELSE sampleRequest.physical END,
            -- Quantity counts physical samples: a digital-only selection leaves it unchanged.
            quantity = CASE WHEN selected.physical = 1
                THEN COALESCE(selected.quantity, sampleRequest.quantity, 1)
                ELSE sampleRequest.quantity END
        OUTPUT
            INSERTED.designId,
            INSERTED.vendor,
            latestStatus.[status],
            CASE
                WHEN INSERTED.physical = 1
                    AND (ISNULL(DELETED.physical, 0) = 0 OR INSERTED.quantity > ISNULL(DELETED.quantity, 1))
                    AND latestStatus.[status] IN ('ACCEPTED', 'SENT', 'RECEIVED') THEN 'ACCEPTED'
                ELSE latestStatus.[status]
            END,
            INSERTED.id,
            CASE WHEN ISNULL(DELETED.photo, 0) = 0 AND INSERTED.photo = 1 THEN 1 ELSE 0 END,
            CASE WHEN ISNULL(DELETED.physical, 0) = 0 AND INSERTED.physical = 1 THEN 1 ELSE 0 END,
            CASE WHEN DELETED.physical = 1 AND INSERTED.quantity <> ISNULL(DELETED.quantity, 1) THEN 1 ELSE 0 END,
            CASE WHEN DELETED.physical = 1 THEN ISNULL(DELETED.quantity, 1) END,
            INSERTED.quantity
        INTO @samplePhysicalUpgraded
            (designId, vendor, previousStatus, nextStatus, sampleRequestId, addedPhoto, addedPhysical,
             quantityChanged, previousQuantity, quantity)
        FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sampleRequest
        JOIN @sampleSelection selected
            ON selected.designId = sampleRequest.designId
        OUTER APPLY (
            SELECT TOP (1) LTRIM(RTRIM(statusTimeline.[status])) AS [status]
            FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE statusTimeline
            WHERE statusTimeline.sampleRequestId = sampleRequest.id
                AND statusTimeline.po IS NULL
                AND statusTimeline.quoteRequest = 0
            ORDER BY statusTimeline.id DESC
        ) latestStatus
        WHERE sampleRequest.cancelledAt IS NULL
            AND sampleRequest.approvedAt IS NULL
            AND ((selected.photo = 1 AND ISNULL(sampleRequest.photo, 0) = 0)
                OR (selected.physical = 1 AND ISNULL(sampleRequest.physical, 0) = 0)
                OR (selected.physical = 1 AND selected.quantity <> ISNULL(sampleRequest.quantity, 1)))
            AND ISNULL(latestStatus.[status], '') <> 'CANCELLED'
            -- The physical selection is for this order, so only its vendors' requests are upgraded.
            AND EXISTS (
                SELECT 1
                FROM #offShoreSKUs sku
                JOIN dbo.DESIGN_ORDERS demand
                    ON demand.design = sku.id
                    AND demand.vendor = sampleRequest.vendor
                    AND demand.po IS NULL
                    AND demand.[status] < 2
                    AND demand.orderType = @demandOrderType
                JOIN dbo.DESIGN_ORDER_DTL detail
                    ON detail.id = demand.id
                    AND detail.orderId = @id
                WHERE sku.id = sampleRequest.designId
            );

        INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
            po, designId, quoteRequest, createdBy, messageType, [message], sampleRequestId
        )
        SELECT
            NULL,
            upgraded.designId,
            0,
            @approvalActor,
            'LW_USER',
            CONCAT(
                CASE upgraded.nextStatus
                    WHEN 'REQUESTED' THEN 'Requested'
                    WHEN 'REJECTED' THEN 'Rejected'
                    WHEN 'ACCEPTED' THEN 'Accepted'
                    ELSE 'Updated'
                END,
                ' - Sample Request | ', @approvalActor,
                CHAR(13), CHAR(10),
                CASE
                    WHEN upgraded.addedPhoto = 1 AND upgraded.addedPhysical = 1 THEN 'Digital and physical samples added for '
                    WHEN upgraded.addedPhysical = 1 THEN 'Physical sample added for '
                    WHEN upgraded.addedPhoto = 1 THEN 'Digital sample added for '
                    ELSE 'Sample quantity changed for '
                END, upgraded.designId,
                ' from vendor ', upgraded.vendor, ' by ', @approvalActor,
                CASE
                    WHEN upgraded.addedPhysical = 1 THEN CONCAT('. Quantity: ', upgraded.quantity)
                    WHEN upgraded.quantityChanged = 1 THEN CONCAT(
                        '. Quantity changed from ', upgraded.previousQuantity, ' to ', upgraded.quantity
                    )
                END,
                CASE
                    WHEN upgraded.nextStatus = 'ACCEPTED' AND upgraded.previousStatus IN ('SENT', 'RECEIVED') THEN CONCAT(
                        CHAR(13), CHAR(10),
                        'Status moved back from ', upgraded.previousStatus,
                        ' to ACCEPTED because the physical sample request changed during Manager Approval.'
                    )
                    ELSE ''
                END
            ),
            upgraded.sampleRequestId
        FROM @samplePhysicalUpgraded upgraded;

        INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
            po, designId, quoteRequest, [status], sampleRequestId
        )
        SELECT NULL, upgraded.designId, 0, upgraded.nextStatus, upgraded.sampleRequestId
        FROM @samplePhysicalUpgraded upgraded
        WHERE upgraded.nextStatus IS NOT NULL
            AND (upgraded.addedPhysical = 1 OR upgraded.nextStatus <> upgraded.previousStatus);

        IF EXISTS (
            SELECT 1
            FROM @bypassSample selected
            WHERE NOT EXISTS (
                    SELECT 1 FROM #offShoreSKUs sku WHERE sku.id = selected.id
                )
                OR EXISTS (
                    SELECT 1
                    FROM CRCDATA.dbo.PO11 purchaseHistory
                    WHERE LTRIM(RTRIM(purchaseHistory.ITEM_NUMB)) = LTRIM(RTRIM(selected.id))
                )
        )
        BEGIN
            ;THROW 50004, 'A selected Sample Request bypass is no longer eligible.', 1;
        END;

        DECLARE @sampleBypassed TABLE (
            designId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            sampleRequestId INT NOT NULL
        );

        -- If another order already opened the same design/vendor request, approve that request.
        -- The request is marked bypassed (no sample fee at PO creation) only when the vendor never
        -- started on it. If the request EVER reached ACCEPTED, SENT or RECEIVED in its lifecycle, sample
        -- work may already exist, so it stays chargeable even if a later issue moved it to REJECTED.
        -- This matches the backfill in TableModifications/AddSampleRequestBypassed.sql.
        UPDATE sampleRequest
        SET approvedAt = SYSDATETIME(),
            byPassed = CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE started
                    WHERE started.sampleRequestId = sampleRequest.id
                        AND started.po IS NULL
                        AND started.quoteRequest = 0
                        AND LTRIM(RTRIM(started.[status])) IN ('ACCEPTED', 'SENT', 'RECEIVED')
                ) THEN 0
                ELSE 1
            END
        OUTPUT INSERTED.designId, INSERTED.vendor, INSERTED.id
        INTO @sampleBypassed (designId, vendor, sampleRequestId)
        FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sampleRequest
        JOIN (SELECT DISTINCT id FROM @bypassSample) selected
            ON selected.id = sampleRequest.designId
        WHERE sampleRequest.approvedAt IS NULL
            AND sampleRequest.cancelledAt IS NULL
            AND NOT EXISTS (
                SELECT 1
                FROM CRCDATA.dbo.PO11 purchaseHistory
                WHERE LTRIM(RTRIM(purchaseHistory.ITEM_NUMB)) = LTRIM(RTRIM(sampleRequest.designId))
            )
            -- The rush decision is for this order, so only its vendors' requests are bypassed.
            AND EXISTS (
                SELECT 1
                FROM dbo.DESIGN_ORDERS demand
                JOIN dbo.DESIGN_ORDER_DTL detail
                    ON detail.id = demand.id
                    AND detail.orderId = @id
                WHERE demand.design = sampleRequest.designId
                    AND demand.vendor = sampleRequest.vendor
                    AND demand.po IS NULL
                    AND demand.[status] < 2
                    AND demand.orderType = @demandOrderType
            );

        -- Otherwise create the audit record already approved and marked bypassed. No request is
        -- exposed to the vendor and CreateDesignPO3 does not charge a sample fee for it.
        INSERT INTO dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST (
            designId,
            createdBy,
            vendor,
            requiredBy,
            photo,
            physical,
            approvedAt,
            byPassed,
            designOrdersId
        )
        OUTPUT INSERTED.designId, INSERTED.vendor, INSERTED.id
        INTO @sampleBypassed (designId, vendor, sampleRequestId)
        SELECT
            sku.id,
            'no-reply@levelwear.com',
            demand.vendor,
            SYSDATETIME(),
            1,
            0,
            SYSDATETIME(),
            1,
            demand.id
        FROM (SELECT DISTINCT id FROM #offShoreSKUs) sku
        JOIN (SELECT DISTINCT id FROM @bypassSample) selected
            ON selected.id = sku.id
        -- One row per vendor of this order's demand for the design (its newest demand row).
        CROSS APPLY (
            SELECT orderDemand.id, orderDemand.vendor
            FROM (
                SELECT
                    activeDemand.id,
                    activeDemand.vendor,
                    ROW_NUMBER() OVER (PARTITION BY activeDemand.vendor ORDER BY activeDemand.id DESC) AS rn
                FROM dbo.DESIGN_ORDERS activeDemand
                WHERE activeDemand.design = sku.id
                    AND activeDemand.po IS NULL
                    AND activeDemand.[status] < 2
                    AND activeDemand.orderType = @demandOrderType
                    AND activeDemand.vendor IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM dbo.DESIGN_ORDER_DTL detail
                        WHERE detail.id = activeDemand.id AND detail.orderId = @id
                    )
            ) orderDemand
            WHERE orderDemand.rn = 1
        ) demand
        WHERE (
                @testData = 1
                OR EXISTS (
                SELECT 1
                FROM dbo.OFFSHORE_DESIGN_VENDOR_USER vendorUser
                WHERE vendorUser.VEND_NUMB = demand.vendor
                    AND vendorUser.activeVendor = 1
                )
            )
            -- One non-cancelled request per design and vendor, matching
            -- UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR.
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST existingRequest
                    WITH (UPDLOCK, SERIALIZABLE)
                WHERE existingRequest.designId = sku.id
                    AND existingRequest.vendor = demand.vendor
                    AND existingRequest.cancelledAt IS NULL
            );

        -- Each bypassed design must now be approved at this order's vendors. Checking the design alone
        -- would accept another vendor's approval (for example 00000) once both can have requests.
        IF EXISTS (
            SELECT 1
            FROM (SELECT DISTINCT id FROM @bypassSample) selected
            WHERE NOT EXISTS (
                    -- At least one of this order's vendors has an approved request for the design.
                    SELECT 1
                    FROM dbo.DESIGN_ORDERS demand
                    JOIN dbo.DESIGN_ORDER_DTL detail
                        ON detail.id = demand.id
                        AND detail.orderId = @id
                    JOIN dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sampleRequest
                        ON sampleRequest.designId = demand.design
                        AND sampleRequest.vendor = demand.vendor
                        AND sampleRequest.cancelledAt IS NULL
                        AND sampleRequest.approvedAt IS NOT NULL
                    WHERE demand.design = selected.id
                        AND demand.po IS NULL
                        AND demand.[status] < 2
                        AND demand.orderType = @demandOrderType
                )
                OR EXISTS (
                    -- No eligible vendor of this order is left without an approved request.
                    SELECT 1
                    FROM dbo.DESIGN_ORDERS demand
                    JOIN dbo.DESIGN_ORDER_DTL detail
                        ON detail.id = demand.id
                        AND detail.orderId = @id
                    WHERE demand.design = selected.id
                        AND demand.po IS NULL
                        AND demand.[status] < 2
                        AND demand.orderType = @demandOrderType
                        AND demand.vendor IS NOT NULL
                        AND (
                            @testData = 1
                            OR EXISTS (
                                SELECT 1
                                FROM dbo.OFFSHORE_DESIGN_VENDOR_USER vendorUser
                                WHERE vendorUser.VEND_NUMB = demand.vendor
                                    AND vendorUser.activeVendor = 1
                            )
                        )
                        AND NOT EXISTS (
                            SELECT 1
                            FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sampleRequest
                            WHERE sampleRequest.designId = demand.design
                                AND sampleRequest.vendor = demand.vendor
                                AND sampleRequest.cancelledAt IS NULL
                                AND sampleRequest.approvedAt IS NOT NULL
                        )
                )
        )
        BEGIN
            ;THROW 50005, 'A selected Sample Request bypass could not be approved.', 1;
        END;

        INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
            po, designId, quoteRequest, createdBy, messageType, [message], sampleRequestId
        )
        SELECT
            NULL,
            bypassed.designId,
            0,
            @approvalActor,
            'LW_USER',
            CONCAT(
                'Received - Sample Request | ', @approvalActor,
                CHAR(13), CHAR(10),
                @approvalActor, ' approved the Sample Request for ', bypassed.designId,
                ' without a physical sample because the design requires rush processing.'
            ),
            bypassed.sampleRequestId
        FROM @sampleBypassed bypassed;

        INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
            po, designId, quoteRequest, [status], sampleRequestId
        )
        SELECT NULL, bypassed.designId, 0, 'RECEIVED', bypassed.sampleRequestId
        FROM @sampleBypassed bypassed;

        INSERT INTO dbo.ORDER_TIMELINE (id, orderId, [date], [type], comment, [user])
        SELECT
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CONCAT(
                'The Sample Request for design ', bypassed.designId,
                ' was automatically approved without a physical sample for rush processing.'
            ),
            'no-reply@levelwear.com'
        FROM @sampleBypassed bypassed;
    
        DECLARE @sampleInserted TABLE (
            designId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            photo BIT NOT NULL,
            physical BIT NOT NULL,
            sampleRequestId INT NOT NULL,
            quantity INT NULL
        )

        INSERT INTO dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST (
            designId,
            createdBy,
            vendor,
            requiredBy,
            photo,
            physical,
            eta,
            etd,
            designOrdersId,
            quantity
        )
        OUTPUT
            INSERTED.designId,
            INSERTED.vendor,
            INSERTED.photo,
            INSERTED.physical,
            INSERTED.id,
            INSERTED.quantity
        INTO @sampleInserted (
            designId,
            vendor,
            photo,
            physical,
            sampleRequestId,
            quantity
        )
        SELECT 
            a.id,
            'no-reply@levelwear.com',
            designOrder.vendor,
            DATEADD(WEEK, 2, SYSDATETIME()),
            COALESCE(selected.photo, 1),
            COALESCE(selected.physical, 0),
            DATEADD(WEEK, 2, SYSDATETIME()),
            DATEADD(WEEk, 1, SYSDATETIME()),
            designOrder.id,
            -- Physical sample count; NULL for digital-only, including automatic requests without a selection.
            CASE WHEN selected.physical = 1 THEN COALESCE(selected.quantity, 1) END
        -- Check both members of each newly grouped pair, including a partner outside this order.
        -- Choose one active demand row per design and vendor so this INSERT cannot create duplicates.
        FROM (SELECT id FROM #offShoreSKUs UNION SELECT designId FROM @moqMembers) a
        LEFT JOIN @sampleSelection selected ON selected.designId = a.id
        CROSS APPLY (
            SELECT orderDemand.id, orderDemand.vendor, orderDemand.po, orderDemand.[status]
            FROM (
                SELECT
                    activeDemand.id,
                    activeDemand.vendor,
                    activeDemand.po,
                    activeDemand.[status],
                    ROW_NUMBER() OVER (
                        PARTITION BY activeDemand.vendor
                        ORDER BY CASE
                            WHEN activeDemand.orderType = @demandOrderType AND detail.id IS NOT NULL THEN 0
                            WHEN activeDemand.orderType = @demandOrderType THEN 1
                            ELSE 2
                        END, activeDemand.id DESC
                    ) AS rn
                FROM dbo.DESIGN_ORDERS activeDemand
                LEFT JOIN dbo.DESIGN_ORDER_DTL detail ON detail.id = activeDemand.id AND detail.orderId = @id
                LEFT JOIN @moqMembers member ON member.designId = a.id AND member.vendor = activeDemand.vendor
                WHERE activeDemand.design = a.id
                    AND activeDemand.[status] < 2
                    AND activeDemand.po IS NULL
                    AND activeDemand.vendor IS NOT NULL
                    AND (
                        (activeDemand.orderType = @demandOrderType AND detail.id IS NOT NULL)
                        OR (member.designId IS NOT NULL AND activeDemand.quantity > 0
                            AND ((@demandOrderType = 1 AND activeDemand.orderType IN (1, 2, 3))
                                OR (@demandOrderType = 4 AND activeDemand.orderType = 4)))
                    )
            ) orderDemand
            WHERE orderDemand.rn = 1
        ) designOrder
        LEFT JOIN @moqMembers moq ON moq.designId = a.id AND moq.vendor = designOrder.vendor
        -- Production mode combines ORDER, IN_HOUSE and ORDER_BONUS for the vendor. Test mode uses
        -- only isolated TEST demand. The 10% safety amount does not apply to IN_HOUSE or TEST.
        -- Test mode skips only the physical/quantity threshold; every other guard still applies.
        WHERE (
            @testData = 1
            OR selected.designId IS NOT NULL
            OR (
                COALESCE(moq.groupQuantity, (
                    SELECT SUM(CASE
                        WHEN combinedDemand.orderType IN (2, 4) THEN combinedDemand.quantity
                        ELSE CEILING(combinedDemand.quantity * 1.10)
                    END)
                    FROM dbo.DESIGN_ORDERS combinedDemand
                    WHERE combinedDemand.design = a.id
                        AND COALESCE(combinedDemand.vendor, '') = COALESCE(designOrder.vendor, '')
                        AND combinedDemand.po IS NULL
                        AND combinedDemand.[status] < 2
                        AND (
                            (@testData = 1 AND combinedDemand.orderType = 4)
                            OR (@testData = 0 AND combinedDemand.orderType IN (1, 2, 3))
                        )
                )) >= 101
                AND NOT EXISTS (
                    SELECT 1
                    FROM CRCDATA..PO11 po11
                    WHERE po11.ITEM_NUMB = a.id
                )
            )
        )
        -- One non-cancelled request per design and vendor, matching
        -- UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR.
        AND NOT EXISTS (
            SELECT 1
            FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sr
                WITH (UPDLOCK, SERIALIZABLE)
            WHERE sr.designId = a.id
                AND sr.vendor = designOrder.vendor
                AND sr.cancelledAt IS NULL
        )
        AND (
            @testData = 1
            OR EXISTS (
            SELECT 1
            FROM dbo.OFFSHORE_DESIGN_VENDOR_USER vu
            WHERE vu.vend_numb = designOrder.vendor
                AND vu.activeVendor = 1
            )
        )
        AND EXISTS (
            SELECT 1
            FROM dbo.ORDER_DESIGNS_FILES productionFile
            WHERE productionFile.id = a.id
                AND productionFile.fileType = 'prod'
        )
        AND EXISTS (
            SELECT 1 
            FROM dbo.ORDER_DESIGNS od
            WHERE od.prodFilesApproved = 1
                AND od.id = a.id
        )
        AND designOrder.vendor IS NOT NULL
        AND designOrder.po IS NULL
        AND designOrder.[status] < 2;

        INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
            po,
            designId,
            quoteRequest,
            createdBy,
            messageType,
            [message],
            sampleRequestId
        ) 
        SELECT
            NULL,
            a.designId,
            0,
            @approvalActor,
            'LW_USER',
            CONCAT(
                'Requested - Sample Request | ', @approvalActor,
                CHAR(13), CHAR(10),
                CASE
                    WHEN a.photo = 1 AND a.physical = 1 THEN 'Photo & Physical '
                    WHEN a.physical = 1 THEN 'Physical '
                    ELSE 'Photo '
                END,
                'sample requested for ', a.designId, ' from vendor ', a.vendor, ' by ', @approvalActor,
                -- Quantity is the number of physical samples, so digital-only requests omit it.
                CASE WHEN a.physical = 1 THEN CONCAT('. Quantity: ', a.quantity) END
            ),
            a.sampleRequestId
        FROM @sampleInserted a

        INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
            po,
            designId,
            quoteRequest,
            [status],
            sampleRequestId
        ) 
        SELECT 
            NULL,
            a.designId,
            0,
            'REQUESTED',
            a.sampleRequestId
        FROM @sampleInserted a

        -- INSERT INTO dbo.ORDER_TIMELINE (
        --     id, 
        --     orderId,
        --     [date],
        --     [type],
        --     comment,
        --     [user]
        -- ) 
        -- SELECT 
        --     NEWID(),
        --     @id,
        --     SYSDATETIME(),
        --     2,
        --     CONCAT('A Sample Request was created for design ', a.designId, ' for vendor ', a.vendor, ' by ', @approvalActor, '.'),
        --     'no-reply@levelwear.com'
        -- FROM @sampleInserted a;

        DECLARE @designList VARCHAR(MAX);
        DECLARE @count INT;

        SELECT
            @count = COUNT(*)
        FROM @sampleInserted;

        -- Each design goes on its own indented line below the heading.
        SELECT @designList = (
            SELECT
                CHAR(13) + CHAR(10) + CHAR(9) +
                a.designId +
                ' | Vendor: ' + a.vendor + ' | ' +
                CASE
                    WHEN a.photo = 1 AND a.physical = 1 THEN 'Photo & Physical'
                    WHEN a.physical = 1 THEN 'Physical'
                    ELSE 'Photo'
                END +
                CASE WHEN a.physical = 1 THEN ' | Quantity: ' + CAST(a.quantity AS VARCHAR(10)) ELSE '' END
            FROM @sampleInserted a
            FOR XML PATH(''), TYPE
        ).value('.', 'VARCHAR(MAX)');

        IF @count > 0
        BEGIN
            INSERT INTO dbo.ORDER_TIMELINE (
                id,
                orderId,
                [date],
                [type],
                comment,
                [user]
            )
            VALUES (
                NEWID(),
                @id,
                SYSDATETIME(),
                2,
                CONCAT(
                    CASE
                        WHEN @count > 1 THEN 'Sample Requests were created for designs:'
                        ELSE 'Sample Request was created for design:'
                    END,
                    @designList,
                    CHAR(13), CHAR(10),
                    'Created by: ', @approvalActor
                ),
                'no-reply@levelwear.com'
            );
        END;

        -- ====== Art Production Request ======

        DECLARE @artInserted TABLE (
            designId VARCHAR(12) NOT NULL,
            id INT NOT NULL
        );

        INSERT INTO dbo.OFFSHORE_ART_PRODUCTION_REQUEST (
            designId,
            method
        )
        OUTPUT
            INSERTED.designId,
            INSERTED.id
        INTO @artInserted (
            designId,
            id
        )
        -- One row per design: UX_OFFSHORE_ART_PRODUCTION_REQUEST_ACTIVE allows a single open request,
        -- and NOT EXISTS below cannot catch duplicates produced by this same SELECT (a design with
        -- several methods in #offShoreSKUs, or several active demand rows).
        SELECT
            a.id,
            MIN(a.method)
        FROM #offShoreSKUs a
        WHERE EXISTS (
            SELECT 1
            FROM dbo.DESIGN_ORDERS do
            WHERE do.design = a.id
                AND do.[status] < 2
                AND do.orderType = @demandOrderType
        )
        AND (
            NOT EXISTS (
                SELECT 1 
                FROM ORDER_DESIGNS_FILES odf
                WHERE odf.id = a.id 
                    AND odf.fileType = 'prod'
            )
            OR NOT EXISTS (
                SELECT 1
                FROM dbo.ORDER_DESIGNS od
                WHERE od.id = a.id
                    AND od.prodFilesApproved = 1
            )
        )
        AND NOT EXISTS (
            SELECT 1 
            FROM OFFSHORE_ART_PRODUCTION_REQUEST oapr WITH (UPDLOCK, SERIALIZABLE)
            WHERE oapr.designId = a.id
                AND oapr.completedOn IS NULL
                AND oapr.[status] <> 99
        )
        GROUP BY a.id;

        INSERT INTO dbo.OFFSHORE_ART_PRODUCTION_TIMELINE (
            requestId,
            messageType,
            [message]
        )
        SELECT
            a.id,
            'SYSTEM',
            CONCAT('An Art Production Request was created for design ', a.designId, ' by the System.')
        FROM @artInserted a;

        INSERT INTO dbo.ORDER_TIMELINE (
            id, 
            orderId,
            [date],
            [type],
            comment,
            [user]
        ) 
        SELECT 
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CONCAT('An Art Production Request was created for design ', a.designId, ' by the System.'),
            'no-reply@levelwear.com'
        FROM @artInserted a;

        -- Keep every open Art Production Request in the correct work queue, including requests
        -- that existed before this execution and therefore are not present in @artInserted.
        -- Without a Production file, an unapproved request remains active work for an artist.
        UPDATE od
        SET od.prodFilesApproved = NULL
        FROM dbo.ORDER_DESIGNS od
        JOIN #offShoreSKUs a
            ON a.id = od.id
        WHERE od.prodFilesApproved IS NOT NULL
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.ORDER_DESIGNS_FILES productionFile
                WHERE productionFile.id = od.id
                    AND productionFile.fileType = 'prod'
            );

        -- Once a Production file exists, an unapproved design moves to the manager's approval
        -- queue. Preserve prodFilesApproved = 1 so an already approved file is not reopened.
        UPDATE od
        SET od.prodFilesApproved = 0
        FROM dbo.ORDER_DESIGNS od
        JOIN #offShoreSKUs a
            ON a.id = od.id
        WHERE od.prodFilesApproved IS NULL
            AND EXISTS (
                SELECT 1
                FROM dbo.ORDER_DESIGNS_FILES productionFile
                WHERE productionFile.id = od.id
                    AND productionFile.fileType = 'prod'
            )
            AND EXISTS (
                SELECT 1
                FROM dbo.OFFSHORE_ART_PRODUCTION_REQUEST request
                WHERE request.designId = od.id
                    AND request.completedOn IS NULL
                    AND request.[status] <> 99
            );

        -- Heal an existing open request whose Production file was already approved. The approval bit
        -- is authoritative, so preserve it and complete the request even if its file record is missing.
        -- Restricting this to @artInserted would leave older open requests out of every manager view.
        UPDATE request
        SET request.[status] = 1,
            request.completedOn = SYSDATETIME(),
            request.completedBy = 'no-reply@levelwear.com'
        FROM dbo.OFFSHORE_ART_PRODUCTION_REQUEST request
        JOIN #offShoreSKUs sku
            ON sku.id = request.designId
        WHERE request.[status] = 0
            AND request.completedBy IS NULL
            AND request.completedOn IS NULL
            AND EXISTS (
                SELECT 1
                FROM dbo.ORDER_DESIGNS approvedDesign
                WHERE approvedDesign.id = request.designId
                    AND approvedDesign.prodFilesApproved = 1
            );
 
        -- ===================================== Quote Requests ========================================            

        DECLARE @quoteInserted TABLE (
            designId VARCHAR(12) NOT NULL,
            vendor VARCHAR(5) NOT NULL,
            quoteRequestId INT NOT NULL
        )

        INSERT INTO dbo.OFFSHORE_DESIGN_QUOTE_REQUEST (
            vendor,
            designId,
            createdBy,
            designOrdersId
        ) 
        OUTPUT 
            INSERTED.designId,
            INSERTED.vendor,
            INSERTED.quoteRequestId
        INTO @quoteInserted (
            designId,
            vendor,
            quoteRequestId
        )
        SELECT 
            designOrder.vendor,
            a.id,
            'no-reply@levelwear.com',
            designOrder.id
        -- One row per design: #offShoreSKUs can list a design once per method, and NOT EXISTS below
        -- cannot catch duplicates produced by this same SELECT.
        FROM (SELECT DISTINCT id FROM #offShoreSKUs) a
        JOIN dbo.DESIGN_ORDERS designOrder
            ON designOrder.design = a.id
            AND designOrder.orderType = @demandOrderType
        WHERE NOT EXISTS (
            SELECT 1 
            FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST qr 
                WITH (UPDLOCK, SERIALIZABLE)
            WHERE qr.designId = a.id
                AND qr.vendor = designOrder.vendor
                AND ISNULL(qr.[status], 0) <> 99 -- a cancelled quote does not block a new one
        )   
        AND (
            @testData = 1
            OR EXISTS (
            SELECT 1
            FROM dbo.OFFSHORE_DESIGN_VENDOR_USER vu
            WHERE vu.vend_numb = designOrder.vendor
                AND vu.activeVendor = 1
            )
        )
        AND EXISTS (
            SELECT 1 
            FROM dbo.ORDER_DESIGNS_FILES odf 
            WHERE odf.id = a.id 
                AND odf.fileType = 'prod'
        )
        AND EXISTS (
            SELECT 1
            FROM dbo.ORDER_DESIGNS od
            WHERE od.id = a.id 
                AND od.prodFilesApproved = 1
        )
        AND designOrder.vendor IS NOT NULL
        AND designOrder.po IS NULL
        AND designOrder.[status] < 2;


        INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (
            po,
            designId,
            quoteRequest,
            createdBy,
            messageType,
            [message],
            quoteRequestId
        )        
        SELECT 
            NULL,
            a.designId,
            1,
            @approvalActor,
            'LW_USER',
            CONCAT(
                'Requested - Quote Request | ', @approvalActor,
                CHAR(13), CHAR(10),
                'Quote requested for ', a.designId, ' from vendor ', a.vendor, ' by ', @approvalActor
            ),
            a.quoteRequestId
        FROM @quoteInserted A

        INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (
            po,
            designId,
            quoteRequest,
            [status],
            quoteRequestId
        )
        SELECT 
            NULL,
            a.designId,
            1,
            'REQUESTED',
            a.quoteRequestId
        FROM @quoteInserted a

        INSERT INTO dbo.ORDER_TIMELINE (
            id, 
            orderId,
            [date],
            [type],
            comment,
            [user]
        ) 
        SELECT 
            NEWID(),
            @id,
            SYSDATETIME(),
            2,
            CONCAT('A Quote Request was created for design ', a.designId, ' for vendor ', a.vendor, ' by ', @approvalActor, '.'),
            'no-reply@levelwear.com'
        FROM @quoteInserted a;

        -- =================================================================================================
        
        COMMIT TRANSACTION;

        -- Report OFT only when this order actually has Offshore demand rows. Checking #offShoreSKUs
        -- alone could route an order to Awaiting OFT with no demand, so it could never become ready.
        IF EXISTS (
            SELECT 1
            FROM dbo.DESIGN_ORDER_DTL dod
            JOIN dbo.DESIGN_ORDERS do
                ON do.id = dod.id
            WHERE dod.orderId = @id
                AND do.[status] < 99
                AND do.orderType = @demandOrderType
        )
        BEGIN
            SET @orderIncludesOFT = 1;
        END;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;

        THROW;
    END CATCH
END;
