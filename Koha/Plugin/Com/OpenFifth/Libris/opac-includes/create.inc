<!-- Error Handling -->
[% IF whole.error %]
    <!-- Dispatch on Status -->
    <p>We encountered an error:</p>
    <ol>
        <li>[% whole.status | html %]</li>
        <li>[% whole.message | html %]</li>
    </ol>
[% END %]

[% IF whole.stage == "search_form" %]
    <h2>Search a dummy request</h2>
    <form class="validated" method="post" action="/cgi-bin/koha/opac-illrequests.pl">
    [% INCLUDE 'csrf-token.inc' %]
        <input type="hidden" name="stage" value="[% whole.stage | html %]"/>
        <input type="hidden" name="method" value="[% whole.method | html %]"/>
        <input type="hidden" name="op" value="[% whole.method | html %]"/>
        <input name="backend" id="method" value="[% whole.value.other.backend | html %]" type="hidden"/>
        <fieldset class="rows">
            <ol>
                <li>
                    <label class="required" for="search">Search string: </label>
                    <input class="required" required="required" type="text" name="search" value="" />
                    <span class="required">Required</span>
                </li>
                <li>
                    <label class="required" for="branchcode">Pickup branch: </label>
                    <select class="required" required="required" id="branchcode" name="branchcode">
                        [% FOREACH branch IN branches %]
                            <option value="[% branch.branchcode | html %]">
                        [% branch.branchname | html %]
                            </option>
                        [% END %]
                    </select>
                    <span class="required">Required</span>
                </li>
                <li>
                    <label class="required" for="medium">Request type: </label>
                    <select class="required" required="required" id="medium" name="medium">
                        [% FOREACH medium IN media %]
                            <option value="[% medium | html %]">[% medium | html %]</option>
                        [% END %]
                    </select>
                    <span class="required">Required</span>
                </li>
            </ol>
        </fieldset>
        <fieldset class="action">
            <input type="submit" value="Search"/>
            <a class="cancel" href="/cgi-bin/koha/opac-illrequests.pl">Cancel</a>
        </fieldset>
    </form>

[% ELSIF whole.stage == "search_results" %]
    <h2>Select a dummy request</h2>
    [% IF whole.value.candidates %]
        <table class="table table-bordered table-striped">
            <thead>
                <tr>
                    <th id="id">ID</th>
                    <th id="title">Title</th>
                    <th id="author">Author</th>
                    <th id="select">Select?</th>
                </tr>
            </thead>
            <tbody>
                [% FOREACH candidate IN whole.value.candidates %]
                    <tr>
                        <td>[% candidate.id | html %]</td>
                        <td>[% candidate.title | html %]</td>
                        <td>[% candidate.author | html %]</td>
                        [% target = "/cgi-bin/koha/opac-illrequests.pl"
                        _ "?method=" _ whole.method
                        _ "&amp;stage=" _ whole.stage
                        _ "&amp;backend=" _ whole.value.backend
                        _ "&amp;branchcode=" _ whole.value.branchcode
                        _ "&amp;medium=" _ whole.value.medium
                        _ "&amp;id=" _ candidate.id %]
                        <td>
                            <a class="btn btn-sm btn-default" href="[% target | html %]">Request this item</a>
                        </td>
                    </tr>
                [% END %]
            </tbody>
        </table>
    [% ELSE %]
        <p>We have no results</p>
    [% END %]

[% ELSE %]
    <p>We encountered an unexpected situation</p>

[% END %]
