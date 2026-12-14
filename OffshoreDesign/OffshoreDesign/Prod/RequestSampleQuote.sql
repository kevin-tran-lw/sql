CREATE OR ALTER PROCEDURE dbo.RequestSampleQuote
    @id        VARCHAR(12),
    @variation VARCHAR(3),
    @user      VARCHAR(200),
    @physicalRequested BIT = 0,
    @testData BIT = 0,
    -- Optional JSON object mapping vendors to {mode, quantity}. Legacy mode flags default to one.
    @sampleModes NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @designId VARCHAR(12) = (
        SELECT ISNULL(parentId, id)
        FROM dbo.ORDER_DESIGNS
        WHERE id = @id AND variation = @variation
    );

    IF @designId IS NULL
        RETURN;

    -- The production file must exist (any variation, same as CheckOffShoreDesignOrder3)
    IF NOT EXISTS (SELECT 1 FROM dbo.ORDER_DESIGNS_FILES WHERE id = @designId AND fileType = 'prod')
        RETURN;

    IF NOT EXISTS (SELECT 1 FROM dbo.ORDER_DESIGNS WHERE id = @designId AND prodFilesApproved = 1)
        RETURN;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Claim the open art production request; only one caller wins. The artwork is shared by
        -- every vendor of the design, so it is completed once here, before the per-vendor work below.
        DECLARE @claimed TABLE (id INT);

        UPDATE apr
        SET completedOn = SYSDATETIME(),
            completedBy = @user,
            [status]    = 1          -- completed
        OUTPUT INSERTED.id INTO @claimed
        FROM dbo.OFFSHORE_ART_PRODUCTION_REQUEST apr WITH (UPDLOCK, ROWLOCK)
        WHERE apr.designId = @designId
            AND apr.completedOn IS NULL
            AND apr.[status] <> 99;

        IF NOT EXISTS (SELECT 1 FROM @claimed)
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        -- One demand row per vendor with active demand for the design. A Sample Request and a Quote
        -- Request belong to a design and vendor, so each vendor is evaluated on its own. Test mode only
        -- sees isolated TEST demand; production mode sees ORDER, IN_HOUSE and ORDER_BONUS.
        DECLARE @vendors TABLE (vendor VARCHAR(5) NOT NULL PRIMARY KEY, demandId INT NOT NULL);

        INSERT INTO @vendors (vendor, demandId)
        SELECT picked.vendor, picked.id
        FROM (
            SELECT
                do.vendor,
                do.id,
                ROW_NUMBER() OVER (
                    PARTITION BY do.vendor
                    ORDER BY CASE do.orderType WHEN 1 THEN 0 WHEN 4 THEN 0 ELSE 1 END, do.id DESC
                ) AS rn
            FROM dbo.DESIGN_ORDERS do WITH (UPDLOCK)
            WHERE do.design = @designId
                AND do.[status] < 2
                AND do.po IS NULL
                AND do.vendor IS NOT NULL
                AND (
                    (@testData = 1 AND do.orderType = 4)
                    OR (@testData = 0 AND do.orderType IN (1, 2, 3))
                )
        ) picked
        WHERE picked.rn = 1;

        -- Customer orders behind every vendor's demand, for the art-completion post.
        DECLARE @allCustomerOrders TABLE (orderId NVARCHAR(40) NOT NULL PRIMARY KEY);

        INSERT INTO @allCustomerOrders (orderId)
        SELECT DISTINCT dod.orderId
        FROM @vendors v
        JOIN dbo.DESIGN_ORDER_DTL dod
            ON dod.id = v.demandId;

        -- Requests created after Art Production completes still belong to the latest linked
        -- customer-order approval. Older pending rows without this JSON value fall back to System.
        DECLARE @approvalActor NVARCHAR(200) = (
            SELECT TOP (1)
                NULLIF(LTRIM(RTRIM(JSON_VALUE(pending.bodyJson, '$.approvedBy'))), '')
            FROM @allCustomerOrders customerOrder
            JOIN dbo.OFFSHORE_ORDER_PENDING_SUBMISSION pending
                ON pending.orderId = customerOrder.orderId
            ORDER BY pending.createdAt DESC
        );

        SET @approvalActor = COALESCE(@approvalActor, 'System');

        INSERT INTO dbo.ORDER_TIMELINE (id, orderId, [date], [type], comment, [user])
        SELECT NEWID(), o.orderId, SYSDATETIME(), 2,
            CONCAT('The Art Production Request for design ', @designId, ' was completed by ', @user, '.'),
            @user
        FROM @allCustomerOrders o;

        DECLARE @vendor VARCHAR(5), @demandId INT, @sampleRequestId INT, @quoteRequestId INT;
        DECLARE @mode TINYINT, @photo BIT, @physical BIT, @sampleQuantity INT;
        DECLARE @customerOrders TABLE (orderId NVARCHAR(40) NOT NULL);
        DECLARE @physicalUpgraded TABLE (
            designId VARCHAR(12) NOT NULL,
            previousStatus VARCHAR(20) NULL,
            nextStatus VARCHAR(20) NULL,
            sampleRequestId INT NOT NULL,
            addedPhoto BIT NOT NULL,
            addedPhysical BIT NOT NULL,
            quantityChanged BIT NOT NULL,
            previousQuantity INT NULL,
            quantity INT NULL
        );

        DECLARE vendorCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT vendor, demandId FROM @vendors ORDER BY vendor;

        OPEN vendorCursor;
        FETCH NEXT FROM vendorCursor INTO @vendor, @demandId;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            -- Table variables keep their rows across iterations, so reset them for this vendor.
            DELETE FROM @customerOrders;
            DELETE FROM @physicalUpgraded;

            -- Customer orders behind this vendor's demand, for the same ORDER_TIMELINE posts
            -- CheckOffShoreDesignOrder3 makes.
            INSERT INTO @customerOrders (orderId)
            SELECT DISTINCT dod.orderId
            FROM dbo.DESIGN_ORDER_DTL dod
            WHERE dod.id = @demandId;

            IF @testData = 1
                OR EXISTS (
                    SELECT 1 FROM dbo.OFFSHORE_DESIGN_VENDOR_USER vu
                    WHERE vu.VEND_NUMB = @vendor AND vu.activeVendor = 1
                )
            BEGIN
                -- ---------- Sample Request (conditional) ----------
                -- The selection is scoped to this vendor's linked customer orders.
                SET @mode = CASE WHEN @physicalRequested = 1 THEN 3 ELSE 0 END;
                SET @sampleQuantity = 1;
                SELECT
                    @mode = COALESCE(TRY_CAST(CASE WHEN requested.[type] = 2 THEN requested.[value]
                        ELSE JSON_VALUE(payload.selection, '$.mode') END AS TINYINT), @mode),
                    @sampleQuantity = COALESCE(TRY_CAST(JSON_VALUE(payload.selection, '$.quantity') AS INT), 1)
                FROM OPENJSON(@sampleModes) requested
                CROSS APPLY (
                    SELECT CASE WHEN requested.[type] = 5 THEN requested.[value] END AS selection
                ) payload
                WHERE requested.[key] COLLATE DATABASE_DEFAULT = RTRIM(@vendor);
                SET @photo = @mode & 1;
                SET @physical = (@mode & 2) / 2;
                -- Quantity counts physical samples, so a digital-only request has none.
                IF @physical = 0
                    SET @sampleQuantity = NULL;

                -- Merge selected formats into this vendor's pending request. As with the
                -- Sample Request page's Request Physical Sample action, a request already ACCEPTED, SENT
                -- or RECEIVED returns to ACCEPTED so the vendor ships the physical sample; REQUESTED and
                -- REJECTED keep their status. The quantity only goes up here: this runs after art
                -- approval, when no manager has seen the request's current quantity. Requests saved
                -- before quantity existed count as one physical sample.
                IF @mode <> 0
                BEGIN
                    UPDATE sampleRequest
                    SET photo = CASE WHEN @photo = 1 THEN 1 ELSE sampleRequest.photo END,
                        physical = CASE WHEN @physical = 1 THEN 1 ELSE sampleRequest.physical END,
                        -- Quantity counts physical samples: a digital-only selection leaves it unchanged.
                        quantity = CASE
                            WHEN @physical = 0 THEN sampleRequest.quantity
                            WHEN @sampleQuantity > ISNULL(sampleRequest.quantity, 1) THEN @sampleQuantity
                            ELSE ISNULL(sampleRequest.quantity, 1)
                        END
                    OUTPUT
                        INSERTED.designId,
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
                    INTO @physicalUpgraded
                        (designId, previousStatus, nextStatus, sampleRequestId, addedPhoto, addedPhysical,
                         quantityChanged, previousQuantity, quantity)
                    FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sampleRequest
                    OUTER APPLY (
                        SELECT TOP (1) LTRIM(RTRIM(statusTimeline.[status])) AS [status]
                        FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE statusTimeline
                        WHERE statusTimeline.sampleRequestId = sampleRequest.id
                            AND statusTimeline.po IS NULL
                            AND statusTimeline.quoteRequest = 0
                        ORDER BY statusTimeline.id DESC
                    ) latestStatus
                    WHERE sampleRequest.designId = @designId
                        AND sampleRequest.vendor = @vendor
                        AND sampleRequest.cancelledAt IS NULL
                        AND sampleRequest.approvedAt IS NULL
                        AND ((@photo = 1 AND ISNULL(sampleRequest.photo, 0) = 0)
                            OR (@physical = 1 AND ISNULL(sampleRequest.physical, 0) = 0)
                            OR (@physical = 1 AND @sampleQuantity > ISNULL(sampleRequest.quantity, 1)))
                        AND ISNULL(latestStatus.[status], '') <> 'CANCELLED';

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
                            ' from vendor ', @vendor, ' by ', @approvalActor,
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
                    FROM @physicalUpgraded upgraded;

                    INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (po, designId, quoteRequest, [status], sampleRequestId)
                    SELECT NULL, upgraded.designId, 0, upgraded.nextStatus, upgraded.sampleRequestId
                    FROM @physicalUpgraded upgraded
                    WHERE upgraded.nextStatus IS NOT NULL
                        AND (upgraded.addedPhysical = 1 OR upgraded.nextStatus <> upgraded.previousStatus);
                END;

                -- The automatic threshold uses the vendor's adjusted demand for this design and its MOQ partner.
                -- Explicit selections and test mode bypass the automatic quantity and purchase-history checks.
                DECLARE @sampleDemandQuantity BIGINT = 0;
                IF @testData = 0 AND @mode = 0
                BEGIN
                    DECLARE @groupedDesign VARCHAR(12) = NULL, @groupedPo CHAR(6) = NULL;

                    SELECT TOP (1)
                        @groupedDesign = demand.groupedDesign,
                        @groupedPo = demand.groupedPo
                    FROM dbo.DESIGN_ORDERS demand
                    WHERE demand.design = @designId
                        AND demand.vendor = @vendor
                        AND demand.po IS NULL
                        AND demand.[status] < 2
                        AND demand.orderType IN (1, 2, 3)
                        AND demand.groupedDesign IS NOT NULL
                    ORDER BY CASE WHEN demand.groupedPo IS NOT NULL THEN 0 ELSE 1 END, demand.id;

                    -- Before either design is ordered, the partner must link back in the same active cycle.
                    SELECT @sampleDemandQuantity = COALESCE(SUM(CASE
                        WHEN demand.orderType = 2 THEN demand.quantity
                        ELSE CEILING(demand.quantity * 1.10)
                    END), 0)
                    FROM dbo.DESIGN_ORDERS demand
                    WHERE demand.vendor = @vendor
                        AND demand.po IS NULL
                        AND demand.[status] < 2
                        AND demand.orderType IN (1, 2, 3)
                        AND (
                            demand.design = @designId
                            OR (
                                @groupedPo IS NULL AND demand.design = @groupedDesign
                                AND EXISTS (
                                    SELECT 1
                                    FROM dbo.DESIGN_ORDERS partner
                                    WHERE partner.design = @groupedDesign
                                        AND partner.vendor = @vendor
                                        AND partner.groupedDesign = @designId
                                        AND partner.po IS NULL
                                        AND partner.[status] < 2
                                        AND partner.orderType IN (1, 2, 3)
                                )
                            )
                        );

                    -- The partner's booked quantity already includes any overage.
                    IF @groupedPo IS NOT NULL
                        SELECT @sampleDemandQuantity = @sampleDemandQuantity + COALESCE(MAX(firstLine.unitCount), 0)
                        FROM dbo.OFFSHORE_DESIGN_ORDER_DTL firstLine
                        JOIN dbo.OFFSHORE_DESIGN_ORDER_HDR firstPo ON firstPo.po = firstLine.po
                        WHERE firstLine.po = @groupedPo
                            AND firstLine.designId = @groupedDesign
                            AND firstLine.cancelledAt IS NULL
                            AND firstPo.vendor = @vendor
                            AND firstPo.cancelledAt IS NULL;
                END;

                IF (
                        @testData = 1
                        OR @mode <> 0
                        OR (
                            @sampleDemandQuantity >= 101
                            AND NOT EXISTS (SELECT 1 FROM CRCDATA..PO11 WHERE ITEM_NUMB = @designId)
                        )
                    )
                    -- One non-cancelled request per design and vendor, matching
                    -- UX_OFFSHORE_DESIGN_SAMPLE_REQUEST_ACTIVE_BY_VENDOR.
                    AND NOT EXISTS (
                        SELECT 1 FROM dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST sr WITH (UPDLOCK, SERIALIZABLE)
                        WHERE sr.designId = @designId AND sr.vendor = @vendor AND sr.cancelledAt IS NULL
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM dbo.ORDER_DESIGNS
                        WHERE id = @id
                            AND variation = @variation
                            AND prodFilesApproved = 1
                    )
                BEGIN
                    INSERT INTO dbo.OFFSHORE_DESIGN_SAMPLE_REQUEST
                        (designId, createdBy, vendor, requiredBy, photo, physical, designOrdersId, quantity)
                    VALUES (@designId, 'no-reply@levelwear.com', @vendor, DATEADD(WEEK, 2, SYSDATETIME()),
                        CASE WHEN @mode = 0 THEN 1 ELSE @photo END, @physical, @demandId, @sampleQuantity);

                    SET @sampleRequestId = CAST(SCOPE_IDENTITY() AS INT);

                    INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (po, designId, quoteRequest, createdBy, messageType, [message], sampleRequestId)
                    VALUES (NULL, @designId, 0, @approvalActor, 'LW_USER',
                        CONCAT(
                            'Requested - Sample Request | ', @approvalActor,
                            CHAR(13), CHAR(10),
                            CASE @mode
                                WHEN 3 THEN 'Photo & Physical '
                                WHEN 2 THEN 'Physical '
                                ELSE 'Photo '
                            END,
                            'sample requested for ', @designId, ' from vendor ', @vendor, ' by ', @approvalActor,
                            -- Quantity is the number of physical samples, so digital-only requests omit it.
                            CASE WHEN @physical = 1 THEN CONCAT('. Quantity: ', @sampleQuantity) END
                        ),
                        @sampleRequestId
                    );

                    INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (po, designId, quoteRequest, [status], sampleRequestId)
                    VALUES (NULL, @designId, 0, 'REQUESTED', @sampleRequestId);

                    INSERT INTO dbo.ORDER_TIMELINE (id, orderId, [date], [type], comment, [user])
                    SELECT NEWID(), o.orderId, SYSDATETIME(), 2,
                        CONCAT('A Sample Request was created for design ', @designId, ' for vendor ', @vendor, ' by ', @approvalActor, '.',
                            CASE WHEN @physical = 1 THEN CONCAT(' Physical sample quantity: ', @sampleQuantity, '.') END),
                        'no-reply@levelwear.com'
                    FROM @customerOrders o;
                END;

                -- ---------- Quote Request (always) ----------
                IF NOT EXISTS (
                    SELECT 1 FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST qr WITH (UPDLOCK, SERIALIZABLE)
                    WHERE qr.designId = @designId AND qr.vendor = @vendor
                        AND ISNULL(qr.[status], 0) <> 99 -- a cancelled quote does not block a new one
                )
                BEGIN
                    INSERT INTO dbo.OFFSHORE_DESIGN_QUOTE_REQUEST (vendor, designId, createdBy, designOrdersId)
                    VALUES (@vendor, @designId, 'no-reply@levelwear.com', @demandId);

                    SET @quoteRequestId = CAST(SCOPE_IDENTITY() AS INT);

                    INSERT INTO dbo.OFFSHORE_DESIGN_TIMELINE (po, designId, quoteRequest, createdBy, messageType, [message], quoteRequestId)
                    VALUES (NULL, @designId, 1, @approvalActor, 'LW_USER',
                        CONCAT(
                            'Requested - Quote Request | ', @approvalActor,
                            CHAR(13), CHAR(10),
                            'Quote requested for ', @designId, ' from vendor ', @vendor, ' by ', @approvalActor
                        ),
                        @quoteRequestId
                    );

                    INSERT INTO dbo.OFFSHORE_DESIGN_STATUS_TIMELINE (po, designId, quoteRequest, [status], quoteRequestId)
                    VALUES (NULL, @designId, 1, 'REQUESTED', @quoteRequestId);

                    INSERT INTO dbo.ORDER_TIMELINE (id, orderId, [date], [type], comment, [user])
                    SELECT NEWID(), o.orderId, SYSDATETIME(), 2,
                        CONCAT('A Quote Request was created for design ', @designId, ' for vendor ', @vendor, ' by ', @approvalActor, '.'),
                        'no-reply@levelwear.com'
                    FROM @customerOrders o;
                END;
            END;

            FETCH NEXT FROM vendorCursor INTO @vendor, @demandId;
        END;

        CLOSE vendorCursor;
        DEALLOCATE vendorCursor;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
